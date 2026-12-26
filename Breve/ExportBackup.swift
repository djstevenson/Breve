import AppKit
import BreveCore
import IssueReporting
import SwiftUI

/// A long export or backup in progress, shown in a sheet.
struct ExportProgress: Equatable {
    var title: String
    var done = 0
    var total = 0
}

// File › Export All Notes…, Export Selection… and Back Up Now….
extension WindowModel {
    /// Whether Export Selection… has something to export.
    var canExportSelection: Bool {
        sidebarMode == .files && !selectedItems.isEmpty
    }

    /// Exports both stores into a new "Breve Export <date>" folder, with "iCloud" and
    /// "On This Mac" inside it.
    func exportAllNotes() {
        guard let folder = Self.chooseFolder(
            rememberedAs: "ExportFolder",
            message: String(localized: "Choose where to put the exported notes. A new folder is made inside it.")
        ) else { return }
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        let name = Export.folderName(String(localized: "Breve Export"), existing: Set(existing))
        let destination = folder.appending(path: name, directoryHint: .isDirectory)
        let sources: [Export.Source] = StoreKind.allCases.map { .store($0, directory: String(localized: $0.title)) }
        runExport(sources, to: destination, creating: true)
    }

    /// Exports the selected notes and folders straight into a chosen folder.
    func exportSelection() {
        let sources: [Export.Source] = selectedItems
            .sorted { $0.store.rawValue < $1.store.rawValue }
            .map { item in
                switch item.node {
                case .folder(let id): .folder(item.store, id)
                case .note(let id): .note(item.store, id)
                }
            }
        guard !sources.isEmpty, let folder = Self.chooseFolder(
            rememberedAs: "ExportFolder",
            message: String(localized: "Choose where to put the exported notes.")
        ) else { return }
        runExport(sources, to: folder, creating: false)
    }

    /// Copies both databases into a new "Breve Backup <date>" folder.
    func backUpNow() {
        guard let folder = Self.chooseFolder(
            rememberedAs: "BackupFolder",
            message: String(localized: "Choose where to save the backup. A new folder is made inside it.")
        ) else { return }
        let databases = databases
        exportProgress = ExportProgress(title: String(localized: "Backing Up…"))
        Task.detached {
            let result = Result { try Backup.now(databases, to: folder) }
            await MainActor.run {
                self.exportProgress = nil
                switch result {
                case .success(let backup):
                    Self.showFinished(
                        String(localized: "Backup Saved"),
                        detail: String(localized: "synced.sqlite and local.sqlite were copied to “\(backup.lastPathComponent)”. To restore, quit Breve and copy them back into Breve’s Application Support folder."),
                        reveal: backup
                    )
                case .failure(let error):
                    Self.showError(error, title: String(localized: "The Backup Couldn’t Be Saved"))
                }
            }
        }
    }

    private func runExport(_ sources: [Export.Source], to folder: URL, creating: Bool) {
        let databases = databases
        exportProgress = ExportProgress(title: String(localized: "Exporting…"))
        Task.detached {
            let result = Result { () throws -> Export.Plan in
                let existing = creating ? [] : (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
                let plan = try Export.plan(sources, databases: databases, existingNames: Set(existing))
                if creating {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                }
                // Update the sheet about a hundred times, not once per file.
                let step = max(1, (plan.noteCount + plan.attachmentCount) / 100)
                try Export.write(plan, to: folder, databases: databases) { done, total in
                    guard done % step == 0 || done == total else { return }
                    Task { @MainActor in self.exportProgress?.done = done; self.exportProgress?.total = total }
                }
                return plan
            }
            await MainActor.run {
                self.exportProgress = nil
                switch result {
                case .success(let plan):
                    var detail = String(localized: "\(plan.noteCount) notes and \(plan.attachmentCount) attachments were exported.")
                    if plan.unresolvedLinkCount > 0 {
                        detail += " " + String(localized: "\(plan.unresolvedLinkCount) attachment links point to attachments that no longer exist, and were left as they are.")
                    }
                    Self.showFinished(String(localized: "Export Finished"), detail: detail, reveal: folder)
                case .failure(let error):
                    Self.showError(error, title: String(localized: "The Notes Couldn’t Be Exported"))
                }
            }
        }
    }

    /// Asks for a folder, starting in the one chosen last time for the same purpose.
    private static func chooseFolder(rememberedAs key: String, message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = message
        panel.prompt = String(localized: "Choose")
        if let path = UserDefaults.standard.string(forKey: key) {
            panel.directoryURL = URL(filePath: path, directoryHint: .isDirectory)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        UserDefaults.standard.set(url.path(percentEncoded: false), forKey: key)
        return url
    }

    private static func showFinished(_ title: String, detail: String, reveal url: URL) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Show in Finder"))
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private static func showError(_ error: any Error, title: String) {
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}

/// The sheet shown while exporting or backing up.
struct ExportProgressView: View {
    let progress: ExportProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(progress.title)
                .font(.headline)
            if progress.total > 0 {
                ProgressView(value: Double(progress.done), total: Double(progress.total)) {
                    EmptyView()
                } currentValueLabel: {
                    Text("\(progress.done) of \(progress.total) files")
                }
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
        }
        .padding(20)
        .frame(width: 320)
        .interactiveDismissDisabled()
    }
}
