import BreveCore
import Foundation
import IssueReporting
import Observation
import SwiftUI

/// Navigation state and sidebar actions for one window.
///
/// Kept out of the views so the layout can change later (for example, adding a separate
/// note-list column) without moving logic around.
@Observable
final class WindowModel {
    /// Everything selected in the sidebar (⌘-click and ⇧-click select several items).
    var selectedItems: Set<SidebarItem> = [] {
        didSet {
            // Leave an old version when moving to another note.
            if selectedItems != oldValue { viewedRevision = nil }
        }
    }

    /// A revision of the selected note showing read-only in place of the editor.
    var viewedRevision: RevisionSummary?
    /// Whether the viewed revision highlights how it differs from the current text.
    var showRevisionChanges = true

    /// The selected item when exactly one is selected. Setting it replaces the selection.
    var selection: SidebarItem? {
        get { selectedItems.count == 1 ? selectedItems.first : nil }
        set { selectedItems = newValue.map { [$0] } ?? [] }
    }

    /// The selected notes (folders in the selection are ignored).
    var selectedNotes: Set<NoteRef> {
        Set(selectedItems.compactMap(\.noteRef))
    }
    /// A folder to start renaming inline in the sidebar (e.g. right after New Folder).
    var renameRequest: RenameRequest?

    /// Which list the sidebar shows.
    var sidebarMode = SidebarMode.files
    var searchText = ""
    var searchMode = SearchMode.words
    /// Match Case, for Exact and Regex searches.
    var matchCase = false
    /// Results of a Words search.
    private(set) var searchResults: [SearchHit] = []
    /// Results of an Exact or Regex search.
    private(set) var lineResults: [NoteMatches] = []
    /// Why the search couldn't run (an invalid regex).
    private(set) var searchError: String?
    /// A match to select in the editor, set when a search result line is chosen.
    private(set) var revealRequest: EditorReveal?
    /// Shows the Quick Open panel (⌘P).
    var isShowingQuickOpen = false
    /// The commands the open command palette (⇧⌘P) lists; nil when it's closed.
    var paletteCommands: [PaletteCommand]?
    /// The command chosen in the palette, run once the palette has closed.
    @ObservationIgnored var pendingPaletteCommand: PaletteCommand?
    /// Shows the Import from Apple Notes sheet.
    var isImportingFromNotes = false
    /// Shows the Restore Images from Apple Notes sheet.
    var isRestoringImagesFromNotes = false
    /// Incremented to ask the inspector's tag field to take focus (Note › Add Tag…).
    private(set) var tagFocusRequest = 0
    /// Tags expanded in the Tags sidebar (by `MergedTag.id`), kept while switching modes.
    var expandedTags: Set<String> = []
    /// Incremented to ask the search field to take keyboard focus (Find in Notes, ⇧⌘F).
    private(set) var searchFocusRequest = 0
    /// An export or backup in progress (File › Export…, Back Up Now…).
    var exportProgress: ExportProgress?

    @ObservationIgnored @Dependency(\.breveDatabases) var databases

    struct RenameRequest: Identifiable {
        let store: StoreKind
        let folderID: Folder.ID
        var name: String
        var id: Folder.ID { folderID }
    }

    enum SidebarMode: String, CaseIterable, Identifiable {
        case files
        case search
        case tags
        var id: Self { self }
    }

    enum SearchMode: String, CaseIterable, Identifiable {
        case words
        case exact
        case regex
        var id: Self { self }
    }

    /// Everything that determines a search's results; searching restarts when it changes.
    struct SearchKey: Hashable {
        var text: String
        var mode: SearchMode
        var matchCase: Bool
    }

    var searchKey: SearchKey { SearchKey(text: searchText, mode: searchMode, matchCase: matchCase) }

    // MARK: Searching

    /// Switches the sidebar to Search and focuses the search field.
    func showSearch() {
        sidebarMode = .search
        searchFocusRequest += 1
    }

    /// Whether there is anything to search for. Exact and Regex searches may be just spaces.
    var hasSearchText: Bool {
        searchMode == .words ? !searchText.trimmingCharacters(in: .whitespaces).isEmpty : !searchText.isEmpty
    }

    /// Searches both stores for `searchText` in the current mode.
    func search() async {
        let key = searchKey
        searchError = nil
        guard hasSearchText else {
            searchResults = []
            lineResults = []
            return
        }
        do {
            switch key.mode {
            case .words:
                let results = try await Search.plain(key.text, in: databases)
                // Ignore results for a search the user has already changed.
                guard key == searchKey else { return }
                searchResults = results
            case .exact, .regex:
                let query = LineQuery(key.text, kind: key.mode == .exact ? .exact : .regex, matchCase: key.matchCase)
                let results = try await Search.lines(query, in: databases)
                guard key == searchKey else { return }
                lineResults = results
            }
        } catch is CancellationError {
            // A newer search replaced this one.
        } catch let error as SearchError {
            guard key == searchKey else { return }
            lineResults = []
            searchError = error.localizedDescription
        } catch {
            reportIssue(error)
        }
    }

    /// Opens a note from Exact/Regex results, selecting the match on `line` if given.
    func openMatch(in note: NoteMatches, line: LineMatch?) {
        selection = SidebarItem(store: note.store, node: .note(note.noteID))
        if let line {
            revealRequest = EditorReveal(
                note: NoteRef(store: note.store, id: note.noteID),
                line: line.line,
                columns: line.firstMatch
            )
        }
    }

    // MARK: Tags

    /// Note › Add Tag…: the window shows the inspector and focuses its tag field.
    func requestAddTag() {
        tagFocusRequest += 1
    }

    /// Renames a tag in both stores. Renaming to an existing tag's name merges them.
    func renameTag(_ name: String, to newName: String) {
        guard Tag.normalizedName(newName) != nil else { return }
        withErrorReporting {
            for store in StoreKind.allCases {
                try databases[store].write { db in try Tag.rename(name, to: newName, db: db) }
            }
        }
        // Keep the tag expanded under its new name.
        if expandedTags.remove(name.lowercased()) != nil, let newName = Tag.normalizedName(newName) {
            expandedTags.insert(newName.lowercased())
        }
    }

    /// Deletes a tag from both stores. Notes are kept; they just lose the tag.
    func deleteTag(_ name: String) {
        withErrorReporting {
            for store in StoreKind.allCases {
                try databases[store].write { db in try Tag.delete(named: name, db: db) }
            }
        }
        expandedTags.remove(name.lowercased())
    }

    /// Removes a tag from some notes, in whichever stores they're in.
    func removeTag(_ name: String, from notes: Set<NoteRef>) {
        withErrorReporting {
            for store in StoreKind.allCases {
                let ids = notes.filter { $0.store == store }.map(\.id)
                guard !ids.isEmpty else { continue }
                try databases[store].write { db in
                    for id in ids { try Note.removeTag(named: name, from: id, db: db) }
                }
            }
        }
    }

    // MARK: Quick Open

    func showQuickOpen() {
        isShowingQuickOpen = true
    }

    // MARK: Importing

    func showImportFromNotes() {
        isImportingFromNotes = true
    }

    func showRestoreImagesFromNotes() {
        isRestoringImagesFromNotes = true
    }

    /// Shows a newly imported folder in the Files tree.
    func showImported(folderID: Folder.ID, in store: StoreKind) {
        sidebarMode = .files
        selection = SidebarItem(store: store, node: .folder(folderID))
    }

    // MARK: Creating

    /// Creates a note next to the current selection (inside a selected folder, or beside a
    /// selected note) and selects it.
    func newNote() {
        let (store, folderID) = insertionPoint()
        withErrorReporting {
            let note = try databases[store].write { db in
                try Note.create(in: folderID, db: db)
            }
            selection = SidebarItem(store: store, node: .note(note.id))
        }
    }

    /// Creates a folder next to the current selection, selects it, and asks for a name.
    func newFolder() {
        let (store, parentID) = insertionPoint()
        let name = String(localized: "New Folder")
        withErrorReporting {
            let folder = try databases[store].write { db in
                try Folder.create(named: name, in: parentID, db: db)
            }
            selection = SidebarItem(store: store, node: .folder(folder.id))
            renameRequest = RenameRequest(store: store, folderID: folder.id, name: name)
        }
    }

    /// Where new items go: inside the selected folder, in the selected note's folder,
    /// or at the top level of iCloud when nothing (or several items) is selected.
    private func insertionPoint() -> (StoreKind, Folder.ID?) {
        guard let selection else { return (.iCloud, nil) }
        switch selection.node {
        case .folder(let id):
            return (selection.store, id)
        case .note(let id):
            // `fetchOne` of an optional column gives a double optional: no row vs. NULL.
            let folderID: Folder.ID?? = withErrorReporting {
                try databases[selection.store].read { db in
                    // Not a trashed note's: its folder may be gone.
                    try Note.find(id).where { !$0.isTrashed }.select(\.folderID).fetchOne(db)
                }
            } ?? nil
            return (selection.store, folderID ?? nil)
        }
    }

    // MARK: Renaming

    func commitRename(_ request: RenameRequest) {
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        withErrorReporting {
            try databases[request.store].write { db in
                try Folder.rename(request.folderID, to: name, db: db)
            }
        }
    }

    // MARK: Trashing

    func trash(_ items: Set<SidebarItem>) {
        withErrorReporting {
            for item in items {
                try databases[item.store].write { db in
                    switch item.node {
                    case .folder(let id): try Folder.trash(id, db: db)
                    case .note(let id): try Note.trash(id, db: db)
                    }
                }
            }
        }
        // Trashed folders are only hidden until their notes' changes are safely sent.
        for store in Set(items.filter { $0.folderID != nil }.map(\.store)) {
            FolderPurge.afterDeleting(in: store)
        }
        selectedItems.subtract(items)
    }

    /// Takes trashed notes out of the trash, back into their folders (or the top level, if
    /// those are gone). They stay selected.
    func putBack(_ notes: Set<NoteRef>) {
        withErrorReporting {
            for note in notes {
                try databases[note.store].write { db in try Note.putBack(note.id, db: db) }
            }
        }
    }

    /// Deletes trashed notes for good (others are left alone). Runs off the main thread, as
    /// a big Trash can take a moment.
    func deleteImmediately(_ notes: Set<NoteRef>) {
        selectedItems = selectedItems.filter { item in !(item.noteRef.map(notes.contains) ?? false) }
        Task {
            await withErrorReporting {
                for store in StoreKind.allCases {
                    let ids = notes.filter { $0.store == store }.map(\.id)
                    guard !ids.isEmpty else { continue }
                    _ = try await databases[store].write { db in try Note.deleteFromTrash(ids, db: db) }
                }
            }
        }
    }

    /// Deletes every note in `store`'s trash for good, off the main thread.
    func emptyTrash(in store: StoreKind) {
        // Anything selected in this Trash is about to go.
        selectedItems = selectedItems.filter { item in
            guard item.store == store, let id = item.noteID else { return true }
            let isTrashed = withErrorReporting {
                try databases[store].read { db in try Note.find(id).where(\.isTrashed).fetchCount(db) > 0 }
            } ?? false
            return !isTrashed
        }
        Task {
            await withErrorReporting {
                _ = try await databases[store].write { db in try Note.emptyTrash(db: db) }
            }
        }
    }

    // MARK: Moving

    /// Moves dragged items into `folderID` (`nil` = top level) of `store`, which may be the
    /// other store (see `transfer`).
    ///
    /// Returns `false` if nothing could be moved. Moving a folder into itself or a descendant
    /// is rejected.
    @discardableResult
    func move(_ dragStrings: [String], to folderID: Folder.ID?, in store: StoreKind) -> Bool {
        var movedAny = false
        let items = dragStrings.compactMap { SidebarItem(dragString: $0) }
        let fromOtherStore = items.filter { $0.store != store }
        if !fromOtherStore.isEmpty {
            movedAny = transfer(fromOtherStore, to: store, into: folderID)
        }
        for item in items where item.store == store {
            do {
                try databases[store].write { db in
                    switch item.node {
                    case .note(let id): try Note.move(id, to: folderID, db: db)
                    case .folder(let id): try Folder.move(id, to: folderID, db: db)
                    }
                }
                movedAny = true
            } catch BreveError.folderMoveWouldCreateCycle {
                continue
            } catch {
                reportIssue(error)
            }
        }
        return movedAny
    }

    /// Context menu › Move to iCloud / Move to This Mac: moves items to the top level of the
    /// other store.
    func moveToOtherStore(_ items: Set<SidebarItem>) {
        for store in StoreKind.allCases {
            let fromStore = items.filter { $0.store == store }
            if !fromStore.isEmpty { transfer(Array(fromStore), to: store.other, into: nil) }
        }
    }

    /// Moves items from the other store into `folderID` of `store`: copied, then deleted from
    /// where they were (`Transfer.move`). Moved items stay selected, in their new store.
    @discardableResult
    private func transfer(_ items: [SidebarItem], to store: StoreKind, into folderID: Folder.ID?) -> Bool {
        let source = store.other
        // Editors save any unsaved typing first, while the notes are still where they were.
        NotificationCenter.default.post(name: .breveWillMoveNotes, object: nil)
        let moved = withErrorReporting {
            try Transfer.move(
                notes: Set(items.filter { $0.store == source }.compactMap(\.noteID)),
                folders: Set(items.filter { $0.store == source }.compactMap(\.folderID)),
                from: databases[source],
                to: databases[store],
                into: folderID
            )
        }
        guard let moved, !moved.notes.isEmpty || !moved.folders.isEmpty else { return false }
        if !moved.folders.isEmpty { FolderPurge.afterDeleting(in: source) }
        selectedItems = Set(selectedItems.map { item in
            guard item.store == source else { return item }
            switch item.node {
            case .note(let id) where moved.notes.contains(id), .folder(let id) where moved.folders.contains(id):
                return SidebarItem(store: store, node: item.node)
            default:
                return item
            }
        })
        return true
    }
}

extension Notification.Name {
    /// Posted just before notes move between stores, so editors save unsaved typing first.
    static let breveWillMoveNotes = Notification.Name("BreveWillMoveNotes")
}

// MARK: - Focused value

extension FocusedValues {
    /// The key window's editor, for Note › Save Version.
    @Entry var noteEditor: NoteEditorModel?
    /// Whether the key window's inspector is showing, for the View menu.
    @Entry var inspectorVisible: Binding<Bool>?
    /// The key window's model, so menu commands act on the frontmost window.
    @Entry var windowModel: WindowModel?
}
