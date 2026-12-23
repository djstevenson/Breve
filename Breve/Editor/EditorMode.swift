import SwiftUI

/// What the note pane shows: the Markdown source, the rendered preview, or both.
enum EditorMode: String, CaseIterable, Identifiable {
    case edit
    case split
    case preview

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .edit: "Edit"
        case .split: "Split"
        case .preview: "Preview"
        }
    }

    var systemImage: String {
        switch self {
        case .edit: "square.and.pencil"
        case .split: "rectangle.split.2x1"
        case .preview: "eye"
        }
    }

    /// ⌥⌘1, ⌥⌘2, ⌥⌘3 in the View menu.
    var shortcut: KeyEquivalent {
        switch self {
        case .edit: "1"
        case .split: "2"
        case .preview: "3"
        }
    }
}

extension FocusedValues {
    /// The key window's editor mode, for the View menu.
    @Entry var editorMode: Binding<EditorMode>?
}
