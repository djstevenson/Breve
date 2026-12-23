import BreveCore
import SwiftUI

/// The main window: the sidebar and the selected note.
struct ContentView: View {
    @State private var model = WindowModel()

    var body: some View {
        NavigationSplitView {
            FilesSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 200, ideal: 260)
        } detail: {
            NotePane(selection: model.selection)
        }
        .focusedSceneValue(\.windowModel, model)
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
