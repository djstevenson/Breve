import BreveCore
import SwiftUI

@main struct MyApp: App {
    init() {
        prepareDependencies {
            // If the databases can't be opened there's nothing useful the app can do.
            try! $0.bootstrapDatabase()
        }
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
        }
        .commands {
            BreveCommands()
            EditorModeCommands()
        }
    }
}

/// File menu commands that act on the frontmost window.
struct BreveCommands: Commands {
    @FocusedValue(\.windowModel) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { model?.newNote() }
                .keyboardShortcut("n")
                .disabled(model == nil)
            Button("New Folder") { model?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model == nil)
            Divider()
            Button("New Window") { openWindow(id: "main") }
                .keyboardShortcut("n", modifiers: [.command, .option])
        }
        CommandGroup(replacing: .importExport) {
            Button("Import from Apple Notes…") { model?.showImportFromNotes() }
                .disabled(model == nil)
        }
        CommandGroup(after: .textEditing) {
            Button("Find in Notes…") { model?.showSearch() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(model == nil)
        }
    }
}

/// View menu: switch between Edit, Split and Preview in the frontmost window.
struct EditorModeCommands: Commands {
    @FocusedValue(\.editorMode) private var mode

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            ForEach(EditorMode.allCases) { option in
                Button {
                    mode?.wrappedValue = option
                } label: {
                    Text(option.title)
                }
                .keyboardShortcut(option.shortcut, modifiers: [.command, .option])
                .disabled(mode == nil)
            }
            Divider()
        }
    }
}
