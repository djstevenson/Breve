import AppKit
import BreveCore
import Foundation
import Observation

/// Drives the Import from Apple Notes sheet: installing the reader script, choosing folders,
/// reading and converting notes, and writing them into a store.
///
/// Nothing is written until every chosen note has been read and converted, and then it's
/// written in one transaction, so cancelling (or a failure) leaves Breve unchanged.
@Observable
final class AppleNotesImportModel {
    enum Phase {
        case checking
        /// The reader script isn't installed (or is an older version).
        case needsScript
        case choosingFolders
        case importing
        case finished(Summary)
        case failed(String, canRetry: Bool)
    }

    /// A Notes folder shown in the sheet, with its depth for indentation.
    struct FolderRow: Identifiable, Hashable {
        let folder: NotesFolderInfo
        let depth: Int
        var id: String { folder.id }
    }

    struct Summary {
        var folderID: Folder.ID
        var folderName: String
        var store: StoreKind
        var imported = 0
        var locked = 0
        var unreadable = 0
        var unconvertible = 0
        var tables = 0
        var imagesRemoved = 0
        /// Titles of notes that had images removed, so they can be fixed by hand.
        var notesWithImagesRemoved: [String] = []
        var attachmentsOmitted = 0
    }

    private(set) var phase = Phase.checking
    private(set) var rows: [FolderRow] = []
    var selectedFolderIDs: Set<String> = []
    var destination = StoreKind.iCloud

    /// Progress while importing.
    private(set) var notesDone = 0
    private(set) var notesTotal = 0
    private(set) var currentFolderName = ""

    /// The name of the top-level folder the notes go into.
    static let folderName = String(localized: "Apple Notes")
    /// Recorded as the device name of each note's first revision.
    private static let revisionSource = "Apple Notes import"

    @ObservationIgnored @Dependency(\.breveDatabases) private var databases
    @ObservationIgnored private let reader = AppleNotesReader()
    @ObservationIgnored private var importTask: Task<Void, Never>?

    var selectedNoteCount: Int {
        rows.filter { selectedFolderIDs.contains($0.id) }.reduce(0) { $0 + $1.folder.noteCount }
    }

    // MARK: Steps

    /// Checks the script, then lists Notes' folders.
    func start() async {
        phase = .checking
        guard await reader.installedScriptVersion() == AppleNotesScript.version else {
            phase = .needsScript
            return
        }
        do {
            let folders = try await reader.folders()
            rows = Self.rows(for: folders)
            selectedFolderIDs = Set(rows.filter { !Self.isRecentlyDeleted($0.folder) }.map(\.id))
            phase = .choosingFolders
        } catch {
            phase = .failed(error.localizedDescription, canRetry: true)
        }
    }

    func installScript() async {
        do {
            if try await AppleNotesScript.install() {
                await start()
            }
        } catch {
            phase = .failed(error.localizedDescription, canRetry: true)
        }
    }

    func startImport() {
        let chosen = rows.filter { selectedFolderIDs.contains($0.id) }.map(\.folder)
        let allFolders = rows.map(\.folder)
        let store = destination
        notesDone = 0
        notesTotal = chosen.reduce(0) { $0 + $1.noteCount }
        phase = .importing
        importTask = Task {
            do {
                phase = .finished(try await runImport(chosen: chosen, allFolders: allFolders, into: store))
            } catch is CancellationError {
                phase = .choosingFolders
            } catch {
                phase = .failed(error.localizedDescription, canRetry: false)
            }
        }
    }

    func cancelImport() {
        importTask?.cancel()
    }

    func selectAll(_ selected: Bool) {
        selectedFolderIDs = selected ? Set(rows.map(\.id)) : []
    }

    // MARK: Importing

    private func runImport(
        chosen: [NotesFolderInfo],
        allFolders: [NotesFolderInfo],
        into store: StoreKind
    ) async throws -> Summary {
        let converter = HTMLToMarkdownConverter()
        var summary = Summary(folderID: UUID(), folderName: "", store: store)
        var notesByFolder: [String: [ImportedNote]] = [:]

        for folder in chosen {
            currentFolderName = folder.name
            let doneBefore = notesDone
            let contents = try await reader.contents(ofFolder: folder.id) { read in
                Task { @MainActor in self.notesDone = doneBefore + read }
            }
            summary.locked += contents.lockedCount
            summary.unreadable += contents.failedCount

            let converted = try await converter.convert(contents.notes.map(\.html))
            var notes: [ImportedNote] = []
            for (source, result) in zip(contents.notes, converted) {
                guard let result else {
                    summary.unconvertible += 1
                    continue
                }
                notes.append(
                    ImportedNote(markdown: result.markdown, createdAt: source.createdAt, modifiedAt: source.modifiedAt)
                )
                summary.tables += result.tables
                summary.attachmentsOmitted += result.attachments
                if result.images > 0 {
                    summary.imagesRemoved += result.images
                    let title = deriveTitle(from: result.markdown)
                    summary.notesWithImagesRemoved.append(title.isEmpty ? String(localized: "Untitled") : title)
                }
            }
            notesByFolder[folder.id] = notes
            notesDone = doneBefore + folder.noteCount
        }
        try Task.checkCancellation()

        let root = Self.importTree(folders: allFolders, notes: notesByFolder)
        let (name, source) = (Self.folderName, Self.revisionSource)
        let result = try await databases[store].write { db in
            try Import.write(root, named: name, deviceName: source, db: db)
        }
        summary.folderID = result.folderID
        summary.folderName = result.folderName
        summary.imported = result.noteCount
        return summary
    }

    // MARK: Folder trees

    /// Folders in Notes' order, children after their parent.
    static func rows(for folders: [NotesFolderInfo]) -> [FolderRow] {
        let ids = Set(folders.map(\.id))
        let children = Dictionary(grouping: folders) { folder in
            // A parent outside the list (shouldn't happen) is treated as top level.
            folder.parentID.flatMap { ids.contains($0) ? $0 : nil } ?? ""
        }
        var rows: [FolderRow] = []
        var visited: Set<String> = []
        func add(_ parentID: String, depth: Int) {
            for folder in children[parentID] ?? [] where visited.insert(folder.id).inserted {
                rows.append(FolderRow(folder: folder, depth: depth))
                add(folder.id, depth: depth + 1)
            }
        }
        add("", depth: 0)
        return rows
    }

    /// The folder tree to write: every folder holding imported notes, plus the folders above
    /// it. With more than one Notes account, each account gets its own folder.
    static func importTree(folders: [NotesFolderInfo], notes: [String: [ImportedNote]]) -> ImportFolder {
        let ids = Set(folders.map(\.id))
        let children = Dictionary(grouping: folders) { folder in
            folder.parentID.flatMap { ids.contains($0) ? $0 : nil } ?? ""
        }
        func build(_ folder: NotesFolderInfo) -> ImportFolder? {
            let subfolders = (children[folder.id] ?? []).compactMap(build)
            let own = notes[folder.id] ?? []
            guard !own.isEmpty || !subfolders.isEmpty else { return nil }
            return ImportFolder(name: folder.name, folders: subfolders, notes: own)
        }
        let topLevel = children[""] ?? []
        let accounts = Dictionary(grouping: topLevel, by: \.accountName)
        if accounts.count <= 1 {
            return ImportFolder(name: folderName, folders: topLevel.compactMap(build))
        }
        let accountFolders = accounts.keys.sorted().compactMap { account -> ImportFolder? in
            let built = (accounts[account] ?? []).compactMap(build)
            return built.isEmpty ? nil : ImportFolder(name: account, folders: built)
        }
        return ImportFolder(name: folderName, folders: accountFolders)
    }

    private static func isRecentlyDeleted(_ folder: NotesFolderInfo) -> Bool {
        folder.name == "Recently Deleted" || folder.name == String(localized: "Recently Deleted")
    }
}
