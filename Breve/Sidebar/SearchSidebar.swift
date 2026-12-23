import BreveCore
import SwiftUI

/// The Search mode of the sidebar: a search field and matching notes from both stores.
struct SearchSidebar: View {
    @Bindable var model: WindowModel
    @FocusState private var isFieldFocused: Bool
    /// The selected row of Exact/Regex results.
    @State private var selectedLine: LineResultID?

    /// How long typing must pause before searching.
    private static let debounce = Duration.milliseconds(200)

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                searchField
                HStack(spacing: 6) {
                    Picker("Search Mode", selection: $model.searchMode) {
                        Text("Words").tag(WindowModel.SearchMode.words)
                        Text("Exact").tag(WindowModel.SearchMode.exact)
                        Text("Regex").tag(WindowModel.SearchMode.regex)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Toggle(isOn: $model.matchCase) {
                        Text("Aa").accessibilityLabel("Match Case")
                    }
                    .toggleStyle(.button)
                    .help("Match Case")
                    .disabled(model.searchMode == .words)
                }
                .controlSize(.small)
                if let error = model.searchError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            Divider()
            // Fill the remaining height, so empty states don't shrink the column and pull
            // the search field down to the middle. Empty states sit just under the field.
            results
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .task(id: model.searchKey) {
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            await model.search()
        }
        .onChange(of: model.searchFocusRequest, initial: true) {
            isFieldFocused = true
        }
        .onChange(of: selectedLine) { _, id in
            guard
                let id,
                let note = model.lineResults.first(where: { $0.id == id.note })
            else { return }
            model.openMatch(in: note, line: id.line.flatMap { line in note.lines.first { $0.line == line } })
        }
    }

    private var placeholder: LocalizedStringKey {
        switch model.searchMode {
        case .words: "Search Notes"
        case .exact: "Exact Text"
        case .regex: "Regular Expression"
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $model.searchText)
                .textFieldStyle(.plain)
                .font(model.searchMode == .regex ? .body.monospaced() : .body)
                .autocorrectionDisabled()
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
        if !model.hasSearchText {
            SidebarEmptyState("Search Notes", systemImage: "magnifyingglass", description: emptyDescription)
        } else if model.searchMode == .words {
            if model.searchResults.isEmpty {
                SidebarEmptyState.noResults(for: model.searchText)
            } else {
                List(model.searchResults, selection: $model.selectedItems) { hit in
                    SearchResultRow(hit: hit)
                        .tag(SidebarItem(store: hit.store, node: .note(hit.noteID)))
                }
                .listStyle(.sidebar)
            }
        } else if model.searchError != nil {
            Spacer()
        } else if model.lineResults.isEmpty {
            SidebarEmptyState.noResults(for: model.searchText)
        } else {
            List(selection: $selectedLine) {
                ForEach(model.lineResults) { note in
                    NoteMatchesHeader(note: note)
                        .tag(LineResultID(note: note.id, line: nil))
                    ForEach(note.lines, id: \.line) { line in
                        LineMatchRow(line: line)
                            .tag(LineResultID(note: note.id, line: line.line))
                    }
                    if note.totalLineCount > note.lines.count {
                        Text("\(note.totalLineCount - note.lines.count) more lines")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                            .selectionDisabled()
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private var emptyDescription: LocalizedStringKey {
        switch model.searchMode {
        case .words: "Finds notes containing words that start with what you type."
        case .exact: "Finds the exact text anywhere, even inside words."
        case .regex: "Finds lines matching a regular expression. ^ and $ match at line starts and ends."
        }
    }
}

/// A compact empty state that sits under the search field. (`ContentUnavailableView` wants to
/// fill the available height, which either centres it or, when constrained, grows the window.)
private struct SidebarEmptyState: View {
    let title: LocalizedStringKey
    let systemImage: String
    let description: Text

    init(_ title: LocalizedStringKey, systemImage: String, description: LocalizedStringKey) {
        self.title = title
        self.systemImage = systemImage
        self.description = Text(description)
    }

    static func noResults(for text: String) -> SidebarEmptyState {
        SidebarEmptyState(
            "No Results for “\(text)”",
            systemImage: "magnifyingglass",
            description: "Check the spelling or try a different search mode."
        )
    }

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 4)
            Text(title)
                .font(.headline)
            description
                .font(.callout)
        }
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .padding(.top, 32)
    }
}

/// A row in Exact/Regex results: a note (`line` is nil) or one of its matching lines.
private struct LineResultID: Hashable {
    var note: SearchHit.ID
    var line: Int?
}

/// The note a group of matching lines belongs to.
private struct NoteMatchesHeader: View {
    let note: NoteMatches

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: note.store.systemImage)
                .foregroundStyle(.secondary)
                .imageScale(.small)
                .accessibilityLabel(Text(note.store.title))
            if note.title.isEmpty {
                Text("Untitled").foregroundStyle(.secondary)
            } else {
                Text(note.title).fontWeight(.medium)
            }
            Spacer(minLength: 4)
            Text(note.totalLineCount, format: .number)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .background(.quaternary, in: .capsule)
        }
        .lineLimit(1)
    }
}

/// A matching line: its number and text, with matches highlighted.
private struct LineMatchRow: View {
    let line: LineMatch

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(line.line, format: .number.grouping(.never))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(minWidth: 20, alignment: .trailing)
            Text(highlightedSnippet(line.markedText))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.leading, 4)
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
