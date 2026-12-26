import AppKit
import BreveCore
import Foundation
import IssueReporting
import Observation
import SQLiteData
import UniformTypeIdentifiers

/// Identifies a note across both stores. Also used as the note ID passed to the editor's
/// JavaScript, so edits can be routed to the right note even after switching.
struct NoteRef: Hashable {
    var store: StoreKind
    var id: Note.ID

    var editorKey: String { "\(store.rawValue):\(id.uuidString)" }

    init(store: StoreKind, id: Note.ID) {
        self.store = store
        self.id = id
    }

    init?(editorKey: String) {
        let parts = editorKey.split(separator: ":")
        guard
            parts.count == 2,
            let store = StoreKind(rawValue: String(parts[0])),
            let id = UUID(uuidString: String(parts[1]))
        else { return nil }
        self.init(store: store, id: id)
    }
}

extension SidebarItem {
    var noteRef: NoteRef? { noteID.map { NoteRef(store: store, id: $0) } }
}

/// A request to select text in a note: a search match, chosen in the sidebar.
struct EditorReveal: Equatable {
    var note: NoteRef
    /// 1-based line number.
    var line: Int
    /// UTF-16 offsets within the line.
    var columns: Range<Int>
    /// Distinguishes repeated requests for the same match.
    var id = UUID()
}

/// What the model needs from the editor view.
protocol EditorBridge: AnyObject {
    func load(key: String, text: String)
    func reveal(key: String, line: Int, columns: Range<Int>)
    /// Shows a revision read-only, optionally highlighting how it differs from `current`.
    func showRevision(key: String, text: String, current: String, showChanges: Bool)
    /// Inserts attachment links at the caret, each on its own line.
    func insertLinks(key: String, links: [String])
    /// Swaps in a change made elsewhere, keeping the cursor. Returns `false`, changing nothing,
    /// if the editor no longer holds `expected` because the user has typed since.
    func replace(key: String, expected: String, text: String) async -> Bool
    /// Runs a Table menu command at the caret. Returns whether it applied.
    func tableCommand(_ command: TableCommand) async -> Bool
    /// The table at the caret as CSV, if the caret is in one.
    func tableCSV() async -> String?
    /// Inserts CSV text as a table at the caret. Returns `false` if it's empty or too big.
    func insertCSV(key: String, text: String) async -> Bool
}

/// The Table menu's commands, named as the editor's JavaScript knows them (tableEditing.js).
enum TableCommand: String {
    case insertTable, format
    case insertRowAbove, insertRowBelow, deleteRow, moveRowUp, moveRowDown
    case insertColumnLeft, insertColumnRight, deleteColumn, moveColumnLeft, moveColumnRight
    case alignLeft, alignCenter, alignRight, alignNone
}

/// A revision showing read-only in the editor, in place of the note's text.
struct ShownRevision: Equatable {
    var id: NoteRevision.ID
    var text: String
    var showChanges: Bool
}

/// Loads, saves and revisions the note shown in a window's editor.
///
/// The editor reports every change (at most once per frame). The latest text is kept here and
/// written after a short pause in typing, so switching notes, closing the window or quitting
/// can always save the last keystroke synchronously.
///
/// The open note's text is also watched, for changes made elsewhere: synced from another Mac,
/// or saved by another window. With nothing waiting to be saved, the change is swapped into
/// the editor. Otherwise the user's edit wins when it's saved, and `Note.saveEdit` keeps the
/// other change as a revision.
@Observable
final class NoteEditorModel {
    struct Stats: Equatable {
        var line = 1
        var column = 1
        var words = 0
        /// Whether the caret is in a table (in an editable note).
        var inTable = false
    }

    private(set) var note: NoteRef?
    var stats = Stats()
    /// The revision showing instead of the note's text, if any.
    private(set) var shownRevision: ShownRevision?
    /// When the open note was moved to the trash, if it's there. A trashed note shows read-only.
    private(set) var trashedSince: Date?
    /// Whether the text can't be edited: a revision is showing, or the note is in the trash.
    var isReadOnly: Bool { shownRevision != nil || trashedSince != nil }
    /// A message about attachments for the status bar: progress, a resize, or a problem.
    private(set) var attachmentStatus: AttachmentStatus?

    @ObservationIgnored weak var bridge: EditorBridge? {
        didSet { sendCurrentNote() }
    }

    @ObservationIgnored @Dependency(\.breveDatabases) private var databases
    /// Text received from the editor but not yet saved.
    @ObservationIgnored private var unsaved: (note: NoteRef, text: String)?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var revisionTask: Task<Void, Never>?
    /// Notes edited since their last revision was recorded.
    @ObservationIgnored private var needsRevision: Set<NoteRef> = []
    /// The note's text as the editor last loaded or saved it: the base of the user's edits.
    @ObservationIgnored private var loadedText: String?
    /// Texts this model saved to the open note recently. The note's observation can deliver
    /// one of these after a newer save, and it mustn't be mistaken for a change made elsewhere.
    @ObservationIgnored private var ownSaves: [String] = []
    @ObservationIgnored private var observation: Task<Void, Never>?
    /// A match to select once its note is showing in the editor.
    @ObservationIgnored private var pendingReveal: EditorReveal?
    @ObservationIgnored private var terminationObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var moveObserver: (any NSObjectProtocol)?

    /// How long typing must pause before the text is saved.
    static let saveDelay = Duration.milliseconds(300)
    /// How long editing must pause before a revision is recorded.
    static let revisionDelay = Duration.seconds(30)

    private static let deviceName = Host.current().localizedName ?? "Mac"
    /// Names the revision that keeps a change made elsewhere when the user's edit replaces it.
    private static let replacedChangeName = String(localized: "Changed elsewhere")

    init() {
        // Runs synchronously while the app quits, so the last edit isn't lost.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishEditing() }
        }
        // Notes are about to move to the other store: save while they're still in this one.
        moveObserver = NotificationCenter.default.addObserver(
            forName: .breveWillMoveNotes,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }
    }

    isolated deinit {
        observation?.cancel()
    }

    // MARK: Switching notes

    /// Shows `note` (or nothing), first saving and revisioning the previous note.
    func open(_ note: NoteRef?) {
        guard note != self.note else { return }
        finishEditing()
        self.note = note
        shownRevision = nil
        trashedSince = nil
        stats = Stats()
        loadedText = nil
        ownSaves = []
        observation?.cancel()
        observation = nil
        guard let note else { return }
        let row = withErrorReporting {
            try databases[note.store].read { db in try Note.find(note.id).fetchOne(db) }
        } ?? nil
        loadedText = row?.body
        trashedSince = row.flatMap(Self.trashedSince)
        sendCurrentNote()
        observe(note)
    }

    // MARK: Changes made elsewhere

    private func observe(_ note: NoteRef) {
        let row = FetchOne(Note.find(note.id), database: databases[note.store])
        observation = Task { [weak self] in
            for await row in Observations({ row.wrappedValue }) {
                guard let row else { continue }
                await self?.noteChanged(note, to: row)
            }
        }
    }

    /// When `note` went into the trash (its last change, if that wasn't recorded), or nil.
    nonisolated private static func trashedSince(_ note: Note) -> Date? {
        note.isTrashed ? note.trashedAt ?? note.modifiedAt : nil
    }

    /// The open note in the database is now `row`.
    private func noteChanged(_ note: NoteRef, to row: Note) async {
        guard note == self.note else { return }
        let trashedSince = Self.trashedSince(row)
        if trashedSince != self.trashedSince {
            // Trashed (here or on another Mac) or put back: keep any typing, then show the
            // note read-only, or editable again.
            saveNow()
            self.trashedSince = trashedSince
            loadedText = withErrorReporting {
                try databases[note.store].read { db in try Note.find(note.id).select(\.body).fetchOne(db) }
            } ?? loadedText
            sendCurrentNote()
            return
        }
        let body = row.body
        guard let loadedText, body != loadedText, !ownSaves.contains(body) else { return }
        // Typing is waiting to be saved: it's newer, and saving keeps `body` as a revision.
        if unsaved?.note == note { return }
        guard !isReadOnly, let bridge else {
            // Not editing: show the new text next time (or now, under the revision's changes).
            self.loadedText = body
            if isReadOnly { sendCurrentNote() }
            return
        }
        let accepted = await bridge.replace(key: note.editorKey, expected: loadedText, text: body)
        // If the user typed meanwhile, their edit wins when saved, as above.
        if accepted, note == self.note, self.loadedText == loadedText {
            self.loadedText = body
        }
    }

    /// Saves any unsaved text now and records revisions for everything edited.
    /// Called when switching notes, closing the editor, and quitting.
    func finishEditing() {
        saveNow()
        revisionTask?.cancel()
        recordRevisions()
    }

    private func sendCurrentNote() {
        guard let note, let loadedText else { return }
        if let shownRevision {
            bridge?.showRevision(
                key: note.editorKey,
                text: shownRevision.text,
                current: loadedText,
                showChanges: shownRevision.showChanges
            )
        } else if trashedSince != nil {
            bridge?.showRevision(key: note.editorKey, text: loadedText, current: loadedText, showChanges: false)
        } else {
            bridge?.load(key: note.editorKey, text: loadedText)
            applyReveal()
        }
    }

    // MARK: Revisions

    /// Shows a revision of the current note read-only (`nil` returns to editing).
    func showRevision(_ id: NoteRevision.ID?, showChanges: Bool) {
        guard let note else { return }
        guard let id else {
            if shownRevision != nil {
                shownRevision = nil
                sendCurrentNote()
            }
            return
        }
        // Compare against the latest text.
        saveNow()
        let text: String?
        if shownRevision?.id == id {
            guard shownRevision?.showChanges != showChanges else { return }
            text = shownRevision?.text
        } else {
            text = withErrorReporting {
                try databases[note.store].read { db in try NoteRevision.body(of: id, db: db) }
            } ?? nil
        }
        guard let text else { return }
        shownRevision = ShownRevision(id: id, text: text, showChanges: showChanges)
        sendCurrentNote()
    }

    /// Restores the shown revision into the note and returns to editing it.
    func restoreShownRevision() {
        guard let note, let shownRevision else { return }
        saveNow()
        _ = withErrorReporting {
            try databases[note.store].write { db in
                try Note.restore(toRevision: shownRevision.id, deviceName: Self.deviceName, db: db)
            }
        }
        // Restoring recorded revisions of both versions.
        needsRevision.remove(note)
        self.shownRevision = nil
        loadedText = withErrorReporting {
            try databases[note.store].read { db in
                try Note.find(note.id).select(\.body).fetchOne(db)
            }
        } ?? nil
        sendCurrentNote()
    }

    /// Creates a new note from the shown revision, next to the current note.
    func createNoteFromShownRevision() -> NoteRef? {
        guard let note, let shownRevision else { return nil }
        let created = withErrorReporting {
            try databases[note.store].write { db in
                try Note.createFromRevision(shownRevision.id, deviceName: Self.deviceName, db: db)
            }
        } ?? nil
        return created.map { NoteRef(store: note.store, id: $0.id) }
    }

    /// Note › Save Version: saves and records a revision of the current note now.
    func saveVersion() {
        guard let note, !isReadOnly else { return }
        saveNow()
        needsRevision.insert(note)
        revisionTask?.cancel()
        recordRevisions()
    }

    /// Selects a match in `reveal.note`, now if it's showing, or once it has loaded.
    func reveal(_ reveal: EditorReveal) {
        pendingReveal = reveal
        applyReveal()
    }

    private func applyReveal() {
        guard let reveal = pendingReveal, reveal.note == note, loadedText != nil, let bridge else { return }
        pendingReveal = nil
        bridge.reveal(key: reveal.note.editorKey, line: reveal.line, columns: reveal.columns)
    }

    // MARK: Attachments

    struct AttachmentStatus: Equatable {
        var text: String
        var inProgress = false
        var isProblem = false
    }

    /// A file to attach, from the editor (pasted or dropped) or an Open panel.
    struct IncomingFile: Sendable {
        var name: String
        /// The file's type, if known; otherwise it's worked out from `name`.
        var uti: String?
        var data: Data
    }

    @ObservationIgnored private var statusTask: Task<Void, Never>?

    /// Stores files as attachments of the open note (downscaling large images), and returns
    /// their Markdown links in order. The status bar shows progress, then any resize or problem.
    func attach(_ files: [IncomingFile], toNoteWithKey key: String) async -> [String] {
        guard let note = NoteRef(editorKey: key), note == self.note, !isReadOnly, !files.isEmpty else {
            return []
        }
        let images = files.filter { UTType(filenameExtension: ($0.name as NSString).pathExtension)?.conforms(to: .image) ?? false
            || ($0.uti.flatMap(UTType.init)?.conforms(to: .image) ?? false) }
        let progress: String
        if files.count > 1 {
            progress = String(localized: "Adding \(files.count) files…")
        } else if images.count == 1 {
            progress = String(localized: "Adding photo…")
        } else {
            progress = String(localized: "Adding “\(files[0].name)”…")
        }
        showStatus(AttachmentStatus(text: progress, inProgress: true), for: nil)

        var links: [String] = []
        var resizes: [(name: String, resize: PreparedAttachment.Resize)] = []
        var problems: [String] = []
        for file in files {
            do {
                // Downscaling a large photo takes a moment; keep it off the main thread.
                let prepared = try await Task.detached {
                    try Attachment.prepare(data: file.data, filename: file.name, uti: file.uti)
                }.value
                let attachment = try await databases[note.store].write { db in
                    try Attachment.add(prepared, to: note.id, db: db)
                }
                links.append(attachment.markdownLink)
                if let resize = prepared.resize { resizes.append((file.name, resize)) }
            } catch AttachmentError.tooLarge(let bytes) {
                problems.append(String(
                    localized: "“\(file.name)” is too large to attach (\(Self.size(bytes)); the limit is \(Self.size(Attachment.maximumBytes)))."
                ))
            } catch {
                reportIssue(error)
                problems.append(String(localized: "Couldn't attach “\(file.name)”."))
            }
        }

        if let problem = problems.first {
            showStatus(AttachmentStatus(text: problem, isProblem: true), for: .seconds(10))
        } else if resizes.count == 1, let (name, resize) = resizes.first {
            let from = "\(resize.originalSize.width) × \(resize.originalSize.height)"
            let to = "\(resize.newSize.width) × \(resize.newSize.height)"
            showStatus(
                AttachmentStatus(text: String(
                    localized: "Resized \(name): \(from) → \(to) (\(Self.size(resize.originalBytes)) → \(Self.size(resize.newBytes)))"
                )),
                for: .seconds(8)
            )
        } else if resizes.count > 1 {
            let before = resizes.reduce(0) { $0 + $1.resize.originalBytes }
            let after = resizes.reduce(0) { $0 + $1.resize.newBytes }
            showStatus(
                AttachmentStatus(text: String(
                    localized: "Resized \(resizes.count) images to fit \(Attachment.maximumImageDimension) px (\(Self.size(before)) → \(Self.size(after)))"
                )),
                for: .seconds(8)
            )
        } else {
            showStatus(nil, for: nil)
        }
        return links
    }

    /// Note › Attach File…: choose files, then attach them at the caret.
    func chooseFilesToAttach() {
        guard let note, !isReadOnly else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = String(localized: "Attach")
        guard panel.runModal() == .OK else { return }
        let files = panel.urls.compactMap { url -> IncomingFile? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let uti = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.identifier
            return IncomingFile(name: url.lastPathComponent, uti: uti, data: data)
        }
        Task {
            // CSV files go in as tables, unless they're too big; then they're attached.
            var others: [IncomingFile] = []
            for file in files {
                let isCSV = file.uti.flatMap(UTType.init)?.conforms(to: .commaSeparatedText) ?? false
                    || (file.name as NSString).pathExtension.lowercased() == "csv"
                if isCSV, let text = String(data: file.data, encoding: .utf8),
                    await bridge?.insertCSV(key: note.editorKey, text: text) == true
                {
                    continue
                }
                others.append(file)
            }
            let links = await attach(others, toNoteWithKey: note.editorKey)
            if !links.isEmpty { bridge?.insertLinks(key: note.editorKey, links: links) }
        }
    }

    // MARK: Tables

    /// Whether the Table menu's commands apply: the caret is in a table of an editable note.
    var canEditTable: Bool { note != nil && !isReadOnly && stats.inTable }

    /// Whether a table can be inserted.
    var canInsertTable: Bool { note != nil && !isReadOnly }

    func tableCommand(_ command: TableCommand) {
        guard command == .insertTable ? canInsertTable : canEditTable else { return }
        Task { _ = await bridge?.tableCommand(command) }
    }

    /// Table › Copy as CSV.
    func copyTableAsCSV() {
        guard canEditTable else { return }
        Task {
            guard let csv = await bridge?.tableCSV() else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(csv, forType: .string)
            NSPasteboard.general.setString(csv, forType: NSPasteboard.PasteboardType(UTType.commaSeparatedText.identifier))
        }
    }

    /// Table › Export as CSV…: saves the table at the caret to a file.
    func exportTableAsCSV() {
        guard canEditTable, let note else { return }
        Task {
            guard let csv = await bridge?.tableCSV() else { return }
            let title = withErrorReporting {
                try databases[note.store].read { db in try Note.find(note.id).select(\.title).fetchOne(db) }
            } ?? nil
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.commaSeparatedText]
            panel.nameFieldStringValue = ((title?.isEmpty == false ? title : nil) ?? String(localized: "Table"))
                .replacingOccurrences(of: "/", with: "-") + ".csv"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            withErrorReporting {
                try Data(csv.utf8).write(to: url, options: .atomic)
            }
        }
    }

    private func showStatus(_ status: AttachmentStatus?, for duration: Duration?) {
        statusTask?.cancel()
        attachmentStatus = status
        guard let duration else { return }
        statusTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.attachmentStatus = nil
        }
    }

    private static func size(_ bytes: Int) -> String {
        Int64(bytes).formatted(.byteCount(style: .file))
    }

    // MARK: Messages from the editor

    func editorDidChange(key: String, text: String) {
        guard let note = NoteRef(editorKey: key) else { return }
        // A late edit for a different note than the pending one: save that one first.
        if let unsaved, unsaved.note != note { saveNow() }
        unsaved = (note, text)
        needsRevision.insert(note)

        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
        revisionTask?.cancel()
        revisionTask = Task { [weak self] in
            try? await Task.sleep(for: Self.revisionDelay)
            guard !Task.isCancelled else { return }
            self?.saveNow()
            self?.recordRevisions()
        }
    }

    func editorSelectionDidChange(_ stats: Stats) {
        if self.stats != stats { self.stats = stats }
    }

    /// The web view (re)loaded, e.g. after the editor was hidden and shown again.
    func editorDidBecomeReady() {
        sendCurrentNote()
    }

    // MARK: Saving

    private func saveNow() {
        saveTask?.cancel()
        guard let unsaved else { return }
        self.unsaved = nil
        // The text the edit started from, if it's the open note's.
        let base = unsaved.note == note ? loadedText : nil
        if unsaved.note == note {
            loadedText = unsaved.text
            ownSaves = Array((ownSaves + [unsaved.text]).suffix(10))
        }
        withErrorReporting {
            try databases[unsaved.note.store].write { db in
                if let base {
                    try Note.saveEdit(
                        unsaved.note.id,
                        text: unsaved.text,
                        base: base,
                        replacedChangeName: Self.replacedChangeName,
                        db: db
                    )
                } else {
                    try Note.updateBody(unsaved.note.id, to: unsaved.text, db: db)
                }
            }
        }
    }

    private func recordRevisions() {
        let notes = needsRevision
        needsRevision = []
        for note in notes {
            _ = withErrorReporting {
                try databases[note.store].write { db in
                    try NoteRevision.recordIfChanged(noteID: note.id, deviceName: Self.deviceName, db: db)
                }
            }
        }
    }
}
