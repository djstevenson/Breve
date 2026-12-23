import BreveCore
import SQLiteData
import SwiftUI

/// The detail column: the selected note, or a placeholder.
struct NotePane: View {
    let selection: SidebarItem?

    var body: some View {
        if let selection, let noteID = selection.noteID {
            PlainNoteEditor(store: selection.store, noteID: noteID)
                // A new identity per note resets the editor's state when the selection changes.
                .id(selection)
        } else {
            ContentUnavailableView("No Note Selected", systemImage: "doc.text")
        }
    }
}

/// A temporary plain-text editor, replaced by CodeMirror in phase 3.
///
/// Loads the body once, then saves edits after a short pause in typing and when the
/// view goes away (e.g. switching notes).
private struct PlainNoteEditor: View {
    let store: StoreKind
    let noteID: Note.ID

    @State private var text = ""
    @State private var isLoaded = false
    @Dependency(\.breveDatabases) private var databases

    /// How long typing must pause before the body is saved.
    private static let saveDelay = Duration.milliseconds(500)

    var body: some View {
        TextEditor(text: $text)
            .font(.body.monospaced())
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 8)
            .disabled(!isLoaded)
            .task { await load() }
            .task(id: text) {
                guard isLoaded else { return }
                // Cancelled (and restarted) by every keystroke; only saves once typing pauses.
                try? await Task.sleep(for: Self.saveDelay)
                guard !Task.isCancelled else { return }
                await save()
            }
            .onDisappear {
                guard isLoaded else { return }
                let text = text
                Task { await save(text) }
            }
    }

    private func load() async {
        await withErrorReporting {
            let body = try await databases[store].read { [noteID] db in
                try Note.find(noteID).select(\.body).fetchOne(db)
            }
            text = body ?? ""
            isLoaded = true
        }
    }

    private func save(_ body: String? = nil) async {
        let body = body ?? text
        await withErrorReporting {
            try await databases[store].write { [noteID] db in
                try Note.updateBody(noteID, to: body, db: db)
            }
        }
    }
}
