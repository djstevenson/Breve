import BreveCore
import SwiftUI

/// The Search mode of the sidebar: a search field and matching notes from both stores.
struct SearchSidebar: View {
    @Bindable var model: WindowModel
    @FocusState private var isFieldFocused: Bool

    /// How long typing must pause before searching.
    private static let debounce = Duration.milliseconds(200)

    var body: some View {
        VStack(spacing: 0) {
            searchField
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            Divider()
            results
        }
        .task(id: model.searchText) {
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            await model.search()
        }
        .onChange(of: model.searchFocusRequest, initial: true) {
            isFieldFocused = true
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search Notes", text: $model.searchText)
                .textFieldStyle(.plain)
                .focused($isFieldFocused)
                .onKeyPress(.escape) {
                    model.searchText = ""
                    return .handled
                }
            if !model.searchText.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { model.searchText = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary, in: .rect(cornerRadius: 6))
    }

    @ViewBuilder
    private var results: some View {
        if model.searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView(
                "Search Notes",
                systemImage: "magnifyingglass",
                description: Text("Searches note text in iCloud and On This Mac.")
            )
        } else if model.searchResults.isEmpty {
            ContentUnavailableView.search(text: model.searchText)
        } else {
            List(model.searchResults, selection: $model.selection) { hit in
                SearchResultRow(hit: hit)
                    .tag(SidebarItem(store: hit.store, node: .note(hit.noteID)))
            }
            .listStyle(.sidebar)
        }
    }
}

/// A matching note: its title, which store it's in, and an excerpt with matches highlighted.
private struct SearchResultRow: View {
    let hit: SearchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: hit.store.systemImage)
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                    .accessibilityLabel(Text(hit.store.title))
                if hit.title.isEmpty {
                    Text("Untitled").foregroundStyle(.secondary)
                } else {
                    Text(hit.title).fontWeight(.medium)
                }
            }
            .lineLimit(1)
            Text(highlightedSnippet(hit.snippet))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .padding(.vertical, 2)
    }
}

/// Turns a snippet with `Search.highlightStart`/`highlightEnd` markers into styled text, and
/// collapses line breaks so the excerpt reads as one passage.
func highlightedSnippet(_ snippet: String) -> AttributedString {
    let flattened = snippet.split(whereSeparator: \.isNewline).joined(separator: " ")
    var result = AttributedString()
    var isMatch = false
    var remaining = Substring(flattened)
    while !remaining.isEmpty {
        let marker = isMatch ? Search.highlightEnd : Search.highlightStart
        let end = remaining.range(of: marker)
        var piece = AttributedString(remaining[..<(end?.lowerBound ?? remaining.endIndex)])
        if isMatch {
            piece.font = .callout.bold()
            piece.foregroundColor = .primary
        }
        result += piece
        guard let end else { break }
        remaining = remaining[end.upperBound...]
        isMatch.toggle()
    }
    return result
}
