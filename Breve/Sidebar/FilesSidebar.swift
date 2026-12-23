import BreveCore
import SQLiteData
import SwiftUI

/// The Files mode of the sidebar: one section per store, each a tree of folders and notes.
struct FilesSidebar: View {
    @Bindable var model: WindowModel

    var body: some View {
        List(selection: $model.selection) {
            ForEach(StoreKind.allCases, id: \.self) { store in
                Section {
                    StoreTree(store: store, model: model)
                } header: {
                    Label { Text(store.title) } icon: { Image(systemName: store.systemImage) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                        // Dropping on the section header moves items to the store's top level.
                        .dropDestination(for: String.self) { items, _ in
                            model.move(items, to: nil, in: store)
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: SidebarItem.self) { items in
            contextMenu(for: items)
        }
        .onDeleteCommand {
            if let selection = model.selection {
                model.trash([selection])
            }
        }
        .sheet(item: $model.renameRequest) { request in
            RenameFolderSheet(request: request) { model.commitRename($0) }
        }
    }

    @ViewBuilder
    private func contextMenu(for items: Set<SidebarItem>) -> some View {
        Button("New Note") { model.newNote() }
        Button("New Folder") { model.newFolder() }
        if !items.isEmpty {
            Divider()
            if items.count == 1, let item = items.first, item.folderID != nil {
                Button("Rename…") { renameFolder(item) }
            }
            Button("Move to Trash", role: .destructive) { model.trash(items) }
        }
    }

    private func renameFolder(_ item: SidebarItem) {
        guard let folderID = item.folderID else { return }
        @Dependency(\.breveDatabases) var databases
        let name = withErrorReporting {
            try databases[item.store].read { db in
                try Folder.find(folderID).select(\.name).fetchOne(db)
            }
        }
        model.beginRename(item, currentName: (name ?? nil) ?? "")
    }
}

/// One store's folders and notes, observed live from that store's database.
private struct StoreTree: View {
    let store: StoreKind
    let model: WindowModel
    @FetchAll private var folders: [Folder]
    @FetchAll private var notes: [NoteSummary]

    init(store: StoreKind, model: WindowModel) {
        @Dependency(\.breveDatabases) var databases
        self.store = store
        self.model = model
        _folders = FetchAll(Folder.all, database: databases[store])
        _notes = FetchAll(NoteSummary.untrashed, database: databases[store])
    }

    var body: some View {
        let tree = buildTree(folders: folders, notes: notes)
        if tree.isEmpty {
            Text("No notes")
                .foregroundStyle(.secondary)
                .selectionDisabled()
        } else {
            OutlineGroup(tree, children: \.children) { node in
                row(for: node)
                    .tag(SidebarItem(store: store, node: node.id))
                    .draggable(SidebarItem(store: store, node: node.id).dragString)
            }
        }
    }

    @ViewBuilder
    private func row(for node: TreeNode) -> some View {
        switch node {
        case .folder(let folder, _):
            Label(folder.name, systemImage: "folder")
                .dropDestination(for: String.self) { items, _ in
                    model.move(items, to: folder.id, in: store)
                }
        case .note(let note):
            Label {
                if note.title.isEmpty {
                    Text("Untitled").foregroundStyle(.secondary)
                } else {
                    Text(note.title)
                }
            } icon: {
                Image(systemName: "doc.text")
            }
        }
    }
}

/// Asks for a folder's new name.
private struct RenameFolderSheet: View {
    @State var request: WindowModel.RenameRequest
    let onCommit: (WindowModel.RenameRequest) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            TextField("Name", text: $request.name)
                .onSubmit(commit)
        }
        .formStyle(.grouped)
        .frame(width: 320)
        .navigationTitle("Rename Folder")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Rename", action: commit)
                    .disabled(request.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func commit() {
        onCommit(request)
        dismiss()
    }
}
