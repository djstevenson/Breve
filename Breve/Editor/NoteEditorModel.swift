import AppKit
import BreveCore
import Foundation
import IssueReporting
import Observation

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
}

/// Loads, saves and revisions the note shown in a window's editor.
///
/// The editor reports every change (at most once per frame). The latest text is kept here and
/// written after a short pause in typing, so switching notes, closing the window or quitting
/// can always save the last keystroke synchronously.
@Observable
final class NoteEditorModel {
    struct Stats: Equatable {
        var line = 1
        var column = 1
        var words = 0
    }

    private(set) var note: NoteRef?
    var stats = Stats()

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
    @ObservationIgnored private var loadedText: String?
    /// A match to select once its note is showing in the editor.
    @ObservationIgnored private var pendingReveal: EditorReveal?
    @ObservationIgnored private var terminationObserver: (any NSObjectProtocol)?

    /// How long typing must pause before the text is saved.
    static let saveDelay = Duration.milliseconds(300)
    /// How long editing must pause before a revision is recorded.
    static let revisionDelay = Duration.seconds(30)

    private static let deviceName = Host.current().localizedName ?? "Mac"

    init() {
        // Runs synchronously while the app quits, so the last edit isn't lost.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishEditing() }
        }
    }

    // MARK: Switching notes

    /// Shows `note` (or nothing), first saving and revisioning the previous note.
    func open(_ note: NoteRef?) {
        guard note != self.note else { return }
        finishEditing()
        self.note = note
        stats = Stats()
        loadedText = nil
        guard let note else { return }
        loadedText = withErrorReporting {
            try databases[note.store].read { db in
                try Note.find(note.id).select(\.body).fetchOne(db)
            }
        } ?? nil
        sendCurrentNote()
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
        bridge?.load(key: note.editorKey, text: loadedText)
        applyReveal()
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
        if unsaved.note == note { loadedText = unsaved.text }
        withErrorReporting {
            try databases[unsaved.note.store].write { db in
                try Note.updateBody(unsaved.note.id, to: unsaved.text, db: db)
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
