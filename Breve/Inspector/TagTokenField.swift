import AppKit
import BreveCore
import SwiftUI

/// A note's tags as tokens, using AppKit's `NSTokenField` (as Mail does for addresses).
///
/// Type a name and press Return or comma to add it; existing tags are suggested as you type.
/// Deleting a token removes the tag. Changes are reported straight away through `onAdd` and
/// `onRemove`; the field then shows whatever `tags` says, so the database stays the source
/// of truth.
struct TagTokenField: NSViewRepresentable {
    /// The note's current tags.
    var tags: [String]
    /// Every known tag name, for autocomplete.
    var suggestions: [String]
    /// Changes when the field should take keyboard focus (Note › Add Tag…).
    var focusRequest: Int
    var onAdd: (String) -> Void
    var onRemove: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTokenField {
        let field = NSTokenField()
        field.delegate = context.coordinator
        field.tokenStyle = .rounded
        field.placeholderString = String(localized: "Add Tags")
        field.completionDelay = 0
        field.tokenizingCharacterSet = CharacterSet(charactersIn: ",\n")
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: NSTokenField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        // Don't replace the tokens while the user is typing a new one.
        if coordinator.committed != tags, field.currentEditor() == nil {
            field.objectValue = tags
        }
        coordinator.committed = tags
        if coordinator.lastFocusRequest != focusRequest {
            coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTokenField, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        let height = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 22
        return CGSize(width: width, height: max(height, 22))
    }

    final class Coordinator: NSObject, NSTokenFieldDelegate {
        var parent: TagTokenField?
        weak var field: NSTokenField?
        /// The tags as last saved (before any edits in progress).
        var committed: [String] = []
        var lastFocusRequest: Int?

        /// Tokens being added: tidy them up and drop ones the note already has.
        func tokenField(_ tokenField: NSTokenField, shouldAdd tokens: [Any], at index: Int) -> [Any] {
            var added: [String] = []
            for case let token as String in tokens {
                guard let name = Tag.normalizedName(token),
                    !committed.contains(where: { Tag.namesMatch($0, name) }),
                    !added.contains(where: { Tag.namesMatch($0, name) })
                else { continue }
                added.append(name)
            }
            for name in added { parent?.onAdd(name) }
            return added
        }

        /// Detects deleted tokens.
        func controlTextDidChange(_ notification: Notification) {
            guard let tokens = field?.objectValue as? [String] else { return }
            for tag in committed where !tokens.contains(where: { Tag.namesMatch($0, tag) }) {
                parent?.onRemove(tag)
            }
        }

        func tokenField(
            _ tokenField: NSTokenField,
            completionsForSubstring substring: String,
            indexOfToken tokenIndex: Int,
            indexOfSelectedItem selectedIndex: UnsafeMutablePointer<Int>?
        ) -> [Any]? {
            let typed = substring.hasPrefix("#") ? String(substring.dropFirst()) : substring
            let matches = (parent?.suggestions ?? []).filter { suggestion in
                suggestion.range(of: typed, options: [.caseInsensitive, .anchored]) != nil
                    && !committed.contains(where: { Tag.namesMatch($0, suggestion) })
            }
            selectedIndex?.pointee = matches.isEmpty ? -1 : 0
            return matches
        }
    }
}
