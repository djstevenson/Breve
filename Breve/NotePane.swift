import BreveCore
import SwiftUI

/// The detail column: the selected note in the editor, or a placeholder.
struct NotePane: View {
    let selection: SidebarItem?
    /// How many sidebar items are selected; with more than one, the pane says so instead of
    /// showing an editor.
    var selectedCount = 0
    var mode: EditorMode = .edit
    /// A search match to select in the editor.
    var reveal: EditorReveal?
    @State private var editor = NoteEditorModel()

    var body: some View {
        Group {
            if selection?.noteRef != nil {
                VStack(spacing: 0) {
                    MarkdownEditorView(model: editor, mode: mode)
                    Divider()
                    EditorStatusBar(stats: editor.stats)
                }
            } else if selectedCount > 1 {
                ContentUnavailableView {
                    Label("^[\(selectedCount) Item](inflect: true) Selected", systemImage: "doc.on.doc")
                } description: {
                    Text("Add or remove tags for all of them in the inspector (⌥⌘0).")
                }
            } else {
                ContentUnavailableView("No Note Selected", systemImage: "doc.text")
            }
        }
        .onChange(of: selection?.noteRef, initial: true) { _, note in
            editor.open(note)
        }
        .onChange(of: reveal) { _, reveal in
            if let reveal { editor.reveal(reveal) }
        }
        // The window is closing: save and revision whatever was being edited.
        .onDisappear { editor.finishEditing() }
    }
}

/// Word count and cursor position under the editor.
private struct EditorStatusBar: View {
    let stats: NoteEditorModel.Stats

    var body: some View {
        HStack(spacing: 16) {
            Spacer()
            Text("^[\(stats.words) word](inflect: true)")
            Text("Ln \(stats.line), Col \(stats.column)")
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

#Preview(traits: .dependencies { try $0.bootstrapDatabase() }) {
    @Previewable @State var selection: SidebarItem?
    NotePane(selection: selection)
        .frame(width: 640, height: 420)
        .task {
            @Dependency(\.breveDatabases) var databases
            let note = try? databases.synced.write { db in
                try Note.create(
                    in: nil,
                    body: "# Preview note\n\nSome **Markdown** with a [link](https://example.com).\n\n| A | B |\n| - | - |\n| 1 | 2 |\n\n- [ ] task",
                    db: db
                )
            }
            selection = note.map { SidebarItem(store: .iCloud, node: .note($0.id)) }
        }
}
