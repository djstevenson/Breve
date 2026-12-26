import BreveCore
import SwiftUI

/// The detail column: the selected note in the editor, or a placeholder.
struct NotePane: View {
    let selection: SidebarItem?
    /// How many sidebar items are selected; with more than one, the pane says so instead of
    /// showing an editor.
    var selectedCount = 0
    var mode: EditorMode = .edit
    /// A search match to select in the editor.
    var reveal: EditorReveal?
    /// A revision to show read-only instead of the editor, chosen in the inspector.
    @Binding var viewedRevision: RevisionSummary?
    @Binding var showRevisionChanges: Bool
    /// Selects a note (one made by Restore as New Note).
    var openNote: (NoteRef) -> Void = { _ in }
    /// Takes a trashed note out of the trash.
    var putBack: (NoteRef) -> Void = { _ in }
    /// Deletes a trashed note for good (after the pane has asked).
    var deleteImmediately: (NoteRef) -> Void = { _ in }
    @State private var editor = NoteEditorModel()
    @State private var isConfirmingDelete = false

    init(
        selection: SidebarItem?,
        selectedCount: Int = 0,
        mode: EditorMode = .edit,
        reveal: EditorReveal? = nil,
        viewedRevision: Binding<RevisionSummary?> = .constant(nil),
        showRevisionChanges: Binding<Bool> = .constant(true),
        openNote: @escaping (NoteRef) -> Void = { _ in },
        putBack: @escaping (NoteRef) -> Void = { _ in },
        deleteImmediately: @escaping (NoteRef) -> Void = { _ in }
    ) {
        self.selection = selection
        self.selectedCount = selectedCount
        self.mode = mode
        self.reveal = reveal
        _viewedRevision = viewedRevision
        _showRevisionChanges = showRevisionChanges
        self.openNote = openNote
        self.putBack = putBack
        self.deleteImmediately = deleteImmediately
    }

    /// The viewed revision, if it belongs to the note being shown.
    private var revision: RevisionSummary? {
        guard let viewedRevision, viewedRevision.noteID == selection?.noteID else { return nil }
        return viewedRevision
    }

    /// What the editor should show: the revision (and whether to highlight changes), or nil.
    private struct RevisionRequest: Equatable {
        var id: NoteRevision.ID?
        var showChanges: Bool
    }

    var body: some View {
        Group {
            if selection?.noteRef != nil {
                VStack(spacing: 0) {
                    if let revision {
                        RevisionBanner(
                            revision: revision,
                            showChanges: $showRevisionChanges,
                            copy: copyRevision,
                            restoreAsNewNote: restoreAsNewNote,
                            restore: {
                                editor.restoreShownRevision()
                                viewedRevision = nil
                            },
                            done: { viewedRevision = nil }
                        )
                        Divider()
                    } else if let trashedSince = editor.trashedSince, let note = editor.note {
                        TrashBanner(
                            trashedSince: trashedSince,
                            putBack: { putBack(note) },
                            delete: { isConfirmingDelete = true }
                        )
                        .confirmationDialog(
                            "Delete this note immediately?",
                            isPresented: $isConfirmingDelete
                        ) {
                            Button("Delete", role: .destructive) { deleteImmediately(note) }
                        } message: {
                            Text("You can't undo this.")
                        }
                        Divider()
                    }
                    MarkdownEditorView(model: editor, mode: mode)
                    Divider()
                    EditorStatusBar(stats: editor.stats, attachmentStatus: editor.attachmentStatus)
                }
            } else if selectedCount > 1 {
                ContentUnavailableView {
                    Label("^[\(selectedCount) Item](inflect: true) Selected", systemImage: "doc.on.doc")
                } description: {
                    Text("Add or remove tags for all of them in the inspector (⌥⌘0).")
                }
            } else {
                ContentUnavailableView("No Note Selected", systemImage: "doc.text")
            }
        }
        .onChange(of: selection?.noteRef, initial: true) { _, note in
            editor.open(note)
        }
        .onChange(of: reveal) { _, reveal in
            if let reveal { editor.reveal(reveal) }
        }
        // After the note is opened, so the revision belongs to the note being shown.
        .onChange(of: RevisionRequest(id: revision?.id, showChanges: showRevisionChanges), initial: true) { _, request in
            editor.showRevision(request.id, showChanges: request.showChanges)
        }
        .focusedSceneValue(\.noteEditor, editor)
        // The window is closing: save and revision whatever was being edited.
        .onDisappear { editor.finishEditing() }
    }
}

extension NotePane {
    private func copyRevision() {
        guard let text = editor.shownRevision?.text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func restoreAsNewNote() {
        guard let created = editor.createNoteFromShownRevision() else { return }
        openNote(created)
    }
}

/// Above the editor while an old version is showing: when it's from, and what to do with it.
private struct RevisionBanner: View {
    let revision: RevisionSummary
    @Binding var showChanges: Bool
    var copy: () -> Void
    var restoreAsNewNote: () -> Void
    var restore: () -> Void
    var done: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Version from \(revision.createdAt, format: .dateTime.day().month().year().hour().minute())")
                    .fontWeight(.medium)
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            Toggle("Show Changes", isOn: $showChanges)
                .toggleStyle(.checkbox)
            Menu("More") {
                Button("Copy Text", action: copy)
                Button("Restore as New Note", action: restoreAsNewNote)
            }
            .menuStyle(.button)
            .fixedSize()
            Button("Restore", action: restore)
            Button("Done", action: done)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.borderedProminent)
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var caption: String {
        var parts: [String] = []
        if !revision.deviceName.isEmpty { parts.append(String(localized: "Saved on \(revision.deviceName)")) }
        parts.append(String(localized: "Read-only"))
        if showChanges { parts.append(String(localized: "Red: removed since this version · Green: added since")) }
        return parts.joined(separator: " · ")
    }
}

/// Above a note in the trash: when it will be deleted, and what to do with it.
private struct TrashBanner: View {
    let trashedSince: Date
    var putBack: () -> Void
    var delete: () -> Void

    var body: some View {
        // Redrawn every hour, so the count goes down while the note is showing.
        TimelineView(.periodic(from: .now, by: 3600)) { context in
            HStack(spacing: 12) {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("In the Trash")
                        .fontWeight(.medium)
                    caption(days: Note.daysLeftInTrash(trashedAt: trashedSince, now: context.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                Button("Delete Immediately…", action: delete)
                Button("Put Back", action: putBack)
                    .buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func caption(days: Int) -> Text {
        days == 0
            ? Text("Deleted for good soon · Read-only")
            : Text("Deleted for good in ^[\(days) day](inflect: true) · Read-only")
    }
}

/// Word count and cursor position under the editor.
private struct EditorStatusBar: View {
    let stats: NoteEditorModel.Stats
    var attachmentStatus: NoteEditorModel.AttachmentStatus?

    var body: some View {
        HStack(spacing: 16) {
            if let attachmentStatus {
                HStack(spacing: 6) {
                    if attachmentStatus.inProgress {
                        ProgressView().controlSize(.mini)
                    } else if attachmentStatus.isProblem {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    Text(attachmentStatus.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(attachmentStatus.isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
            Spacer()
            Text("^[\(stats.words) word](inflect: true)")
            Text("Ln \(stats.line), Col \(stats.column)")
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

#Preview(traits: .dependencies { try $0.bootstrapDatabase() }) {
    @Previewable @State var selection: SidebarItem?
    NotePane(selection: selection)
        .frame(width: 640, height: 420)
        .task {
            @Dependency(\.breveDatabases) var databases
            let note = try? databases.synced.write { db in
                try Note.create(
                    in: nil,
                    body: "# Preview note\n\nSome **Markdown** with a [link](https://example.com).\n\n| A | B |\n| - | - |\n| 1 | 2 |\n\n- [ ] task",
                    db: db
                )
            }
            selection = note.map { SidebarItem(store: .iCloud, node: .note($0.id)) }
        }
}
