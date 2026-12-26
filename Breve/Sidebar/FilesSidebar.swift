import BreveCore
import SQLiteData
import SwiftUI

/// The Files mode of the sidebar: one section per store, each a tree of folders and notes,
/// with the store's Trash at the end.
///
/// Observes both databases and hands the trees to `FilesOutlineView`, which draws them with
/// `NSOutlineView`.
struct FilesSidebar: View {
    @Bindable var model: WindowModel

    @FetchAll private var syncedFolders: [Folder]
    @FetchAll private var syncedNotes: [NoteSummary]
    @FetchAll private var localFolders: [Folder]
    @FetchAll private var localNotes: [NoteSummary]
    @FetchAll private var syncedTrash: [TrashedNote]
    @FetchAll private var localTrash: [TrashedNote]

    init(model: WindowModel) {
        @Dependency(\.breveDatabases) var databases
        self.model = model
        _syncedFolders = FetchAll(Folder.all, database: databases.synced)
        _syncedNotes = FetchAll(NoteSummary.untrashed, database: databases.synced)
        _localFolders = FetchAll(Folder.all, database: databases.local)
        _localNotes = FetchAll(NoteSummary.untrashed, database: databases.local)
        _syncedTrash = FetchAll(TrashedNote.all, database: databases.synced)
        _localTrash = FetchAll(TrashedNote.all, database: databases.local)
    }

    var body: some View {
        FilesOutlineView(
            sections: [
                OutlineSection(
                    store: .iCloud,
                    tree: buildTree(folders: syncedFolders, notes: syncedNotes),
                    trash: syncedTrash
                ),
                OutlineSection(
                    store: .local,
                    tree: buildTree(folders: localFolders, notes: localNotes),
                    trash: localTrash
                ),
            ],
            selection: $model.selectedItems,
            renameRequest: $model.renameRequest,
            actions: FilesOutlineActions(
                newNote: { model.newNote() },
                newFolder: { model.newFolder() },
                rename: { store, folderID, name in
                    model.commitRename(.init(store: store, folderID: folderID, name: name))
                },
                trash: { model.trash($0) },
                addTag: { model.requestAddTag() },
                move: { model.move($0, to: $1, in: $2) },
                moveToOtherStore: { model.moveToOtherStore($0) },
                putBack: { model.putBack($0) },
                deleteImmediately: { model.deleteImmediately($0) },
                emptyTrash: { model.emptyTrash(in: $0) },
                export: { model.exportSelection() }
            )
        )
    }
}
