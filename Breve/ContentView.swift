import BreveCore
import SwiftUI

/// The main window: the sidebar and the selected note.
struct ContentView: View {
    @State private var model = WindowModel()
    /// Remembered per window, including across relaunches.
    @SceneStorage("editorMode") private var editorMode = EditorMode.edit
    @SceneStorage("showInspector") private var showInspector = false

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 200, ideal: 260)
        } detail: {
            NotePane(
                selection: model.selection,
                selectedCount: model.selectedItems.count,
                mode: editorMode,
                reveal: model.revealRequest,
                viewedRevision: $model.viewedRevision,
                showRevisionChanges: $model.showRevisionChanges,
                openNote: { model.selection = SidebarItem(store: $0.store, node: .note($0.id)) },
                putBack: { model.putBack([$0]) },
                deleteImmediately: { model.deleteImmediately([$0]) }
            )
                .inspector(isPresented: $showInspector) {
                    NoteInspector(
                        notes: model.selectedNotes,
                        tagFocusRequest: model.tagFocusRequest,
                        viewedRevision: $model.viewedRevision
                    )
                        .inspectorColumnWidth(min: 220, ideal: 260, max: 400)
                        .toolbar {
                            ToolbarItem {
                                Button("Inspector", systemImage: "sidebar.right") { showInspector.toggle() }
                                    .help("Show or hide the inspector (⌥⌘0)")
                            }
                        }
                }
                .toolbar {
                    if model.selection?.noteID != nil {
                        ToolbarItem {
                            Picker("View", selection: $editorMode) {
                                ForEach(EditorMode.allCases) { mode in
                                    Label { Text(mode.title) } icon: { Image(systemName: mode.systemImage) }
                                        .help(Text(mode.title))
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                }
        }
        .sheet(isPresented: $model.isImportingFromNotes) {
            AppleNotesImportView { folderID, store in
                model.showImported(folderID: folderID, in: store)
            }
        }
        .sheet(isPresented: $model.isRestoringImagesFromNotes) {
            AppleNotesImportView(purpose: .restoreImages)
        }
        .sheet(isPresented: .constant(model.exportProgress != nil)) {
            if let progress = model.exportProgress {
                ExportProgressView(progress: progress)
            }
        }
        .sheet(isPresented: Binding(
            get: { model.paletteCommands != nil },
            set: { if !$0 { model.paletteCommands = nil } }
        ), onDismiss: { model.runPendingPaletteCommand() }) {
            CommandPaletteView(commands: model.paletteCommands ?? []) { command in
                model.choosePaletteCommand(command)
            }
        }
        .sheet(isPresented: $model.isShowingQuickOpen) {
            QuickOpenView { note in
                model.selection = SidebarItem(store: note.store, node: .note(note.id))
            }
        }
        .focusedSceneValue(\.windowModel, model)
        .focusedSceneValue(\.editorMode, $editorMode)
        .focusedSceneValue(\.inspectorVisible, $showInspector)
        .onChange(of: model.tagFocusRequest) { showInspector = true }
    }
}

/// The sidebar: a Files / Search switcher above the selected list.
private struct Sidebar: View {
    @Bindable var model: WindowModel

    var body: some View {
        VStack(spacing: 8) {
            Picker("Sidebar", selection: $model.sidebarMode) {
                Label("Files", systemImage: "folder").tag(WindowModel.SidebarMode.files)
                Label("Search", systemImage: "magnifyingglass").tag(WindowModel.SidebarMode.search)
                Label("Tags", systemImage: "tag").tag(WindowModel.SidebarMode.tags)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .labelsHidden()
            .padding(.horizontal, 10)

            Group {
                switch model.sidebarMode {
                case .files: FilesSidebar(model: model)
                case .search: SearchSidebar(model: model)
                case .tags: TagsSidebar(model: model)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            Divider()
            SyncStatusView()
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

#Preview(
    traits: .dependencies {
        try $0.bootstrapDatabase()
        try $0.breveDatabases.seedForPreview()
    }
) {
    ContentView()
}

extension BreveDatabases {
    /// A few folders and notes in each store, for previews.
    func seedForPreview() throws {
        try synced.write { db in
            let personal = try Folder.create(named: "Personal", in: nil, db: db)
            let recipes = try Folder.create(named: "Recipes", in: personal.id, db: db)
            try Folder.create(named: "Travel", in: personal.id, db: db)
            try Note.create(in: recipes.id, body: "# Pancakes\n\n- 2 eggs\n- 200 g flour", db: db)
            try Note.create(in: personal.id, body: "# Reading list", db: db)
            try Note.create(in: nil, body: "# Welcome to Breve\n\nMarkdown notes.", db: db)
            try Note.create(in: nil, db: db)
        }
        try local.write { db in
            let work = try Folder.create(named: "Work", in: nil, db: db)
            try Note.create(in: work.id, body: "# 1:1 notes", db: db)
        }
    }
}
