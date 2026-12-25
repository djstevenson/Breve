import AppKit
import BreveCore
import SwiftUI

/// The Import from Apple Notes sheet, also used for Restore Images from Apple Notes.
struct AppleNotesImportView: View {
    /// Called after a successful import, with the new top-level folder.
    var onImported: (Folder.ID, StoreKind) -> Void

    @State private var model: AppleNotesImportModel
    @Environment(\.dismiss) private var dismiss

    init(
        purpose: AppleNotesImportModel.Purpose = .importNotes,
        onImported: @escaping (Folder.ID, StoreKind) -> Void = { _, _ in }
    ) {
        self.onImported = onImported
        _model = State(initialValue: AppleNotesImportModel(purpose: purpose))
    }

    private var isRestoring: Bool { model.purpose == .restoreImages }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isRestoring {
                Label("Restore Images and Files from Apple Notes", systemImage: "photo.on.rectangle")
                    .font(.title2.bold())
            } else {
                Label("Import from Apple Notes", systemImage: "square.and.arrow.down")
                    .font(.title2.bold())
            }
            content
        }
        .padding(20)
        .frame(width: 520, height: 560, alignment: .topLeading)
        .task { await model.start() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .checking:
            centered { ProgressView("Looking for Apple Notes…") }
            buttons { cancelButton }
        case .needsScript:
            needsScript
        case .choosingFolders:
            chooseFolders
        case .importing:
            importing
        case .finished(let summary):
            finished(summary)
        case .restored(let summary):
            restored(summary)
        case .failed(let message, let canRetry):
            failed(message, canRetry: canRetry)
        }
    }

    // MARK: Steps

    private var needsScript: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Breve needs a small helper script to read your notes.")
                .font(.headline)
            Text(
                "Breve is sandboxed, and Apple Notes doesn't let sandboxed apps read notes directly. Instead, a script saved in Breve's scripts folder reads them on Breve's behalf. It only reads from Notes and never changes anything."
            )
            Text("Click Install Script, then click Save in the dialog that opens (the folder is already chosen).")
                .foregroundStyle(.secondary)
            Spacer()
            buttons {
                cancelButton
                Button("Install Script…") { Task { await model.installScript() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var chooseFolders: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isRestoring {
                Text(
                    "Breve reads the chosen folders again and puts their images and files back into the notes imported from them, in iCloud and On This Mac. A note you haven't edited gets its images where they were; in an edited note, each image goes after the line it followed, or at the end. Files (PDFs…) go at the end of the note. Nothing else changes, and History keeps the text from before."
                )
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Import into:", selection: $model.destination) {
                    ForEach(StoreKind.allCases, id: \.self) { store in
                        Label(store.title, systemImage: store.systemImage).tag(store)
                    }
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
            }

            HStack {
                Text("Folders")
                    .font(.headline)
                Spacer()
                Button("Select All") { model.selectAll(true) }
                Button("Select None") { model.selectAll(false) }
            }
            .controlSize(.small)

            List(model.rows) { row in
                Toggle(isOn: folderBinding(row.id)) {
                    HStack {
                        Text(row.folder.name)
                        Spacer()
                        Text(row.folder.noteCount, format: .number)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .padding(.leading, CGFloat(row.depth) * 16)
            }
            .listStyle(.bordered)

            Group {
                if isRestoring {
                    Text("^[\(model.selectedNoteCount) note](inflect: true) will be read. Both databases are backed up first.")
                } else {
                    Text(
                        "^[\(model.selectedNoteCount) note](inflect: true) will be imported into a new folder, “\(AppleNotesImportModel.folderName)”. Locked notes are skipped."
                    )
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            buttons {
                cancelButton
                Button(isRestoring ? "Restore" : "Import") { model.startImport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selectedNoteCount == 0)
            }
        }
    }

    private var importing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Spacer()
            ProgressView(value: Double(model.notesDone), total: Double(max(model.notesTotal, 1))) {
                Text("Reading “\(model.currentFolderName)”…")
            } currentValueLabel: {
                Text("\(model.notesDone) of \(model.notesTotal) notes")
                    .monospacedDigit()
            }
            Text("Nothing is saved until every note has been read, so you can cancel at any time.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            buttons {
                Button("Cancel", role: .cancel) { model.cancelImport() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func finished(_ summary: AppleNotesImportModel.Summary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("^[\(summary.imported) note](inflect: true) imported into “\(summary.folderName)” in \(summary.store.title).")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                summaryRow("Tables converted", summary.tables)
                summaryRow("Locked notes skipped", summary.locked)
                summaryRow("Images imported", summary.imagesImported)
                summaryRow("Images that couldn't be imported", summary.imagesRemoved)
                summaryRow("Files imported", summary.filesImported)
                summaryRow("Files that couldn't be imported", summary.filesFailed)
                summaryRow("Other attachments not imported", summary.attachmentsOmitted)
                summaryRow("Notes that couldn't be read", summary.unreadable + summary.unconvertible)
            }
            if !summary.notesWithImagesRemoved.isEmpty {
                Text("Notes missing images:")
                    .font(.callout.bold())
                List(summary.notesWithImagesRemoved.indices, id: \.self) { index in
                    Text(summary.notesWithImagesRemoved[index])
                        .lineLimit(1)
                }
                .listStyle(.bordered)
            } else {
                Spacer()
            }
            buttons {
                Button("Done") {
                    onImported(summary.folderID, summary.store)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func restored(_ summary: AppleNotesImportModel.RestoreSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("^[\(summary.notesWithImages) Apple note](inflect: true) with images or files found.")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                summaryRow("Unedited notes given their images", summary.notesReplaced)
                summaryRow("Edited notes given images", summary.notesPlaced)
                summaryRow("Images placed after their line", summary.imagesInContext)
                summaryRow("Images added at the end", summary.imagesAppended)
                summaryRow("Files added at the end", summary.filesAdded)
                summaryRow("Notes that already had them", summary.notesAlreadyRestored)
                summaryRow("Images that couldn't be read", summary.imagesFailed)
                summaryRow("Files that couldn't be read", summary.filesFailed)
            }
            if let backupFolder = summary.backupFolder {
                Button("Show Backups in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([backupFolder])
                }
                .controlSize(.small)
            }
            if !summary.unmatched.isEmpty {
                Text("No Breve note found for:")
                    .font(.callout.bold())
                List(summary.unmatched.indices, id: \.self) { index in
                    Text(summary.unmatched[index])
                        .lineLimit(1)
                }
                .listStyle(.bordered)
            } else {
                Spacer()
            }
            buttons {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failed(_ message: String, canRetry: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            Text(isRestoring ? "Nothing was changed." : "Nothing was imported.")
                .foregroundStyle(.secondary)
            Spacer()
            buttons {
                Button("Open Automation Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                cancelButton
                Button("Try Again") { Task { await model.start() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Pieces

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) { dismiss() }
            .keyboardShortcut(.cancelAction)
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack {
            Spacer()
            content()
        }
    }

    private func centered(@ViewBuilder _ content: () -> some View) -> some View {
        content().frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summaryRow(_ label: LocalizedStringKey, _ value: Int) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value, format: .number).monospacedDigit()
        }
    }

    private func folderBinding(_ id: String) -> Binding<Bool> {
        Binding {
            model.selectedFolderIDs.contains(id)
        } set: { isOn in
            if isOn { model.selectedFolderIDs.insert(id) } else { model.selectedFolderIDs.remove(id) }
        }
    }
}
