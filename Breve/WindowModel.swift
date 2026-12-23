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
    var selection: SidebarItem?
    /// A folder to start renaming inline in the sidebar (e.g. right after New Folder).
    var renameRequest: RenameRequest?

    /// Which list the sidebar shows.
    var sidebarMode = SidebarMode.files
    var searchText = ""
    private(set) var searchResults: [SearchHit] = []
    /// Incremented to ask the search field to take keyboard focus (Find in Notes, ⇧⌘F).
    private(set) var searchFocusRequest = 0

    @ObservationIgnored @Dependency(\.breveDatabases) private var databases

    struct RenameRequest: Identifiable {
        let store: StoreKind
        let folderID: Folder.ID
        var name: String
        var id: Folder.ID { folderID }
    }

    enum SidebarMode: String, CaseIterable, Identifiable {
        case files
        case search
        var id: Self { self }
    }

    // MARK: Searching

    /// Switches the sidebar to Search and focuses the search field.
    func showSearch() {
        sidebarMode = .search
        searchFocusRequest += 1
    }

    /// Runs a plain-text search of both stores for `searchText`.
    func search() async {
        let query = searchText
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            searchResults = []
            return
        }
        do {
            let results = try await Search.plain(query, in: databases)
            // Ignore results for a query the user has already changed.
            if query == searchText { searchResults = results }
        } catch {
            reportIssue(error)
        }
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
    /// or at the top level of iCloud when nothing is selected.
    private func insertionPoint() -> (StoreKind, Folder.ID?) {
        guard let selection else { return (.iCloud, nil) }
        switch selection.node {
        case .folder(let id):
            return (selection.store, id)
        case .note(let id):
            // `fetchOne` of an optional column gives a double optional: no row vs. NULL.
            let folderID: Folder.ID?? = withErrorReporting {
                try databases[selection.store].read { db in
                    try Note.find(id).select(\.folderID).fetchOne(db)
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
        if let selection, items.contains(selection) {
            self.selection = nil
        }
    }

    // MARK: Moving

    /// Moves dragged items into `folderID` (`nil` = top level) of `store`.
    ///
    /// Returns `false` if nothing could be moved. Moving between stores is milestone 4,
    /// and moving a folder into itself or a descendant is rejected.
    @discardableResult
    func move(_ dragStrings: [String], to folderID: Folder.ID?, in store: StoreKind) -> Bool {
        var movedAny = false
        let items = dragStrings.compactMap { SidebarItem(dragString: $0) }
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
}

// MARK: - Focused value

extension FocusedValues {
    /// The key window's model, so menu commands act on the frontmost window.
    @Entry var windowModel: WindowModel?
}
