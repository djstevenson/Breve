import AppKit
import BreveCore
import Foundation
import Observation
import UniformTypeIdentifiers

/// Drives the Import from Apple Notes sheet: installing the reader script, choosing folders,
/// reading and converting notes, and writing them into a store. The same sheet restores the
/// images of notes imported before Breve kept them.
///
/// Nothing is written until every chosen note has been read and converted, and then it's
/// written in one transaction (per store), so cancelling (or a failure) leaves Breve unchanged.
@Observable
final class AppleNotesImportModel {
    enum Purpose {
        /// Import notes into a new folder.
        case importNotes
        /// Put images back into notes imported earlier (`Import.restoreImages`).
        case restoreImages
    }

    enum Phase {
        case checking
        /// The reader script isn't installed (or is an older version).
        case needsScript
        case choosingFolders
        case importing
        case finished(Summary)
        case restored(RestoreSummary)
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
        var imagesImported = 0
        var imagesRemoved = 0
        var filesImported = 0
        var filesFailed = 0
        /// Titles of notes missing images or files that couldn't be imported, so they can be
        /// fixed by hand.
        var notesWithImagesRemoved: [String] = []
        var attachmentsOmitted = 0
    }

    /// What Restore Images and Files did, counted over both stores.
    struct RestoreSummary {
        /// Apple notes with images or files.
        var notesWithImages = 0
        /// Unedited notes replaced by the version with images.
        var notesReplaced = 0
        var imagesReplaced = 0
        /// Edited notes that got images.
        var notesPlaced = 0
        var imagesInContext = 0
        var imagesAppended = 0
        var notesAlreadyRestored = 0
        /// Images that couldn't be read or attached.
        var imagesFailed = 0
        /// Files added at the end of notes.
        var filesAdded = 0
        /// Files that couldn't be read or attached.
        var filesFailed = 0
        /// Titles of Apple notes with images that no Breve note matched.
        var unmatched: [String] = []
        /// Where the databases were copied before changing them.
        var backupFolder: URL?
    }

    let purpose: Purpose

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

    init(purpose: Purpose = .importNotes) {
        self.purpose = purpose
    }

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
                switch purpose {
                case .importNotes:
                    phase = .finished(try await runImport(chosen: chosen, allFolders: allFolders, into: store))
                case .restoreImages:
                    phase = .restored(try await runRestore(chosen: chosen))
                }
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

    /// A note read from Notes and converted.
    private struct ReadNote {
        let source: NotesNoteData
        let converted: ConvertedNote
        /// `converted.images`, ready to attach; `nil` for one that can't be.
        let images: [PreparedAttachment?]
        /// Attached files other than images (which come with the HTML), ready to attach.
        var files: [PreparedAttachment] = []
        /// Files that couldn't be read or are too large.
        var filesFailed = 0
    }

    /// What was read from the chosen folders.
    private struct ReadResult {
        var notesByFolder: [String: [ReadNote]] = [:]
        var locked = 0
        var unreadable = 0
        var unconvertible = 0
    }

    /// Reads and converts the notes in the chosen folders, updating the progress.
    private func readNotes(in chosen: [NotesFolderInfo]) async throws -> ReadResult {
        let converter = HTMLToMarkdownConverter()
        var result = ReadResult()
        for folder in chosen {
            currentFolderName = folder.name
            let doneBefore = notesDone
            let contents = try await reader.contents(ofFolder: folder.id) { read in
                Task { @MainActor in self.notesDone = doneBefore + read }
            }
            result.locked += contents.lockedCount
            result.unreadable += contents.failedCount

            let converted = try await converter.convert(contents.notes.map(\.html))
            let attachmentNames = try await reader.attachmentNames(inFolder: folder.id)
            var notes: [ReadNote] = []
            for (source, note) in zip(contents.notes, converted) {
                guard let note else {
                    result.unconvertible += 1
                    continue
                }
                var read = ReadNote(source: source, converted: note, images: await Self.prepare(note.images))
                // Files aren't in the HTML; Notes saves each one for us.
                for (index, name) in (attachmentNames[source.id] ?? []).enumerated() where Self.isFile(name) {
                    try Task.checkCancellation()
                    guard let data = try? await reader.attachmentData(noteID: source.id, index: index),
                        let prepared = await Self.prepare(file: data, named: name)
                    else {
                        read.filesFailed += 1
                        continue
                    }
                    read.files.append(prepared)
                }
                notes.append(read)
            }
            result.notesByFolder[folder.id] = notes
            notesDone = doneBefore + folder.noteCount
        }
        try Task.checkCancellation()
        return result
    }

    /// Prepares a note's images to attach (downscaling large ones), off the main thread.
    private static func prepare(_ images: [ConvertedNote.Image]) async -> [PreparedAttachment?] {
        guard !images.isEmpty else { return [] }
        return await Task.detached {
            images.enumerated().map { index, image in
                guard !image.data.isEmpty else { return nil }
                let type = UTType(mimeType: image.mimeType) ?? .png
                let name = "Image \(index + 1).\(type.preferredFilenameExtension ?? "png")"
                return try? Attachment.prepare(data: image.data, filename: name, uti: type.identifier)
            }
        }.value
    }

    /// Whether an attachment is a file to fetch: images come with the HTML, and attachments
    /// without a name (link previews…) have no file.
    private static func isFile(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        let type = UTType(filenameExtension: (name as NSString).pathExtension)
        return !(type?.conforms(to: .image) ?? false)
    }

    /// Prepares a file to attach, off the main thread; `nil` if it's empty or too large.
    private static func prepare(file data: Data, named name: String) async -> PreparedAttachment? {
        guard !data.isEmpty else { return nil }
        return await Task.detached { try? Attachment.prepare(data: data, filename: name) }.value
    }

    private static func title(of markdown: String) -> String {
        let title = deriveTitle(from: markdown)
        return title.isEmpty ? String(localized: "Untitled") : title
    }

    private func runImport(
        chosen: [NotesFolderInfo],
        allFolders: [NotesFolderInfo],
        into store: StoreKind
    ) async throws -> Summary {
        let read = try await readNotes(in: chosen)
        var summary = Summary(folderID: UUID(), folderName: "", store: store)
        summary.locked = read.locked
        summary.unreadable = read.unreadable
        summary.unconvertible = read.unconvertible

        var notesByFolder: [String: [ImportedNote]] = [:]
        for (folderID, notes) in read.notesByFolder {
            notesByFolder[folderID] = notes.map { note in
                summary.tables += note.converted.tables
                summary.attachmentsOmitted += note.converted.attachments
                let attached = note.images.compactMap { $0 }.count
                let removed = note.converted.imagesDropped + note.images.count - attached
                summary.imagesImported += attached
                summary.imagesRemoved += removed
                summary.filesImported += note.files.count
                summary.filesFailed += note.filesFailed
                if removed > 0 || note.filesFailed > 0 {
                    summary.notesWithImagesRemoved.append(Self.title(of: note.converted.markdownWithoutImages))
                }
                return ImportedNote(
                    markdown: note.converted.markdown,
                    createdAt: note.source.createdAt,
                    modifiedAt: note.source.modifiedAt,
                    images: note.images,
                    files: note.files
                )
            }
        }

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

    /// Puts images back into notes imported earlier, in both stores, after backing them up.
    private func runRestore(chosen: [NotesFolderInfo]) async throws -> RestoreSummary {
        let read = try await readNotes(in: chosen)
        let withAttachments = read.notesByFolder.values.joined().filter {
            !$0.images.isEmpty || !$0.files.isEmpty || $0.filesFailed > 0
        }
        var summary = RestoreSummary(notesWithImages: withAttachments.count)
        summary.imagesFailed = withAttachments.reduce(0) { $0 + $1.images.filter { $0 == nil }.count }
        summary.filesFailed = withAttachments.reduce(0) { $0 + $1.filesFailed }
        // Notes none of whose images or files can be attached have nothing to restore.
        let notes = withAttachments.filter { $0.images.contains { $0 != nil } || !$0.files.isEmpty }
        guard !notes.isEmpty else { return summary }
        let sources = notes.map { note in
            ImageRestoreSource(
                createdAt: note.source.createdAt,
                markdown: note.converted.markdown,
                markdownWithoutImages: note.converted.markdownWithoutImages,
                images: note.images,
                files: note.files
            )
        }

        // A copy of each database first, as before migrations.
        let backups = URL.applicationSupportDirectory.appending(path: "Breve/Backups", directoryHint: .isDirectory)
        let databases = self.databases
        try await Task.detached {
            for store in StoreKind.allCases {
                let name = store == .iCloud ? "synced" : "local"
                try Backup.copy(of: databases[store], named: "\(name)-before-restoring-attachments", to: backups)
            }
        }.value
        summary.backupFolder = backups

        var matched = Array(repeating: false, count: sources.count)
        let deviceName = Host.current().localizedName ?? "Mac"
        for store in StoreKind.allCases {
            let outcomes = try await databases[store].write { db in
                try Import.restoreImages(sources, deviceName: deviceName, db: db)
            }
            for (index, noteOutcomes) in outcomes.enumerated() {
                if !noteOutcomes.isEmpty { matched[index] = true }
                for outcome in noteOutcomes {
                    switch outcome {
                    case .replaced(let images, let files):
                        summary.notesReplaced += 1
                        summary.imagesReplaced += images
                        summary.filesAdded += files
                    case .placed(let inContext, let appended, let files):
                        summary.notesPlaced += 1
                        summary.imagesInContext += inContext
                        summary.imagesAppended += appended
                        summary.filesAdded += files
                    case .alreadyRestored:
                        summary.notesAlreadyRestored += 1
                    }
                }
            }
        }
        summary.unmatched = zip(notes, matched).filter { !$1 }.map { Self.title(of: $0.0.converted.markdownWithoutImages) }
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
