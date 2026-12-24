import BreveCore
import SQLiteData
import SwiftUI

/// The Files mode of the sidebar: one section per store, each a tree of folders and notes.
///
/// Observes both databases and hands the trees to `FilesOutlineView`, which draws them with
/// `NSOutlineView`.
struct FilesSidebar: View {
    @Bindable var model: WindowModel

    @FetchAll private var syncedFolders: [Folder]
    @FetchAll private var syncedNotes: [NoteSummary]
    @FetchAll private var localFolders: [Folder]
    @FetchAll private var localNotes: [NoteSummary]

    init(model: WindowModel) {
        @Dependency(\.breveDatabases) var databases
        self.model = model
        _syncedFolders = FetchAll(Folder.all, database: databases.synced)
        _syncedNotes = FetchAll(NoteSummary.untrashed, database: databases.synced)
        _localFolders = FetchAll(Folder.all, database: databases.local)
        _localNotes = FetchAll(NoteSummary.untrashed, database: databases.local)
    }

    var body: some View {
        FilesOutlineView(
            sections: [
                OutlineSection(store: .iCloud, tree: buildTree(folders: syncedFolders, notes: syncedNotes)),
                OutlineSection(store: .local, tree: buildTree(folders: localFolders, notes: localNotes)),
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
                moveToOtherStore: { model.moveToOtherStore($0) }
            )
        )
    }
}
