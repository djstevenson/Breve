import AppKit
import BreveCore
import SQLiteData
import SwiftUI

/// Quick Open (⌘P): type part of a note's title, then Return to open it.
struct QuickOpenView: View {
    /// Opens the chosen note.
    var open: (NoteRef) -> Void
    @Environment(\.dismiss) private var dismiss

    @FetchAll private var syncedNotes: [QuickOpenNote]
    @FetchAll private var localNotes: [QuickOpenNote]
    @FetchAll private var syncedFolders: [Folder]
    @FetchAll private var localFolders: [Folder]

    @State private var query = ""
    /// Owns the results table, including which row is selected.
    @State private var table = QuickOpenTableController()

    init(open: @escaping (NoteRef) -> Void) {
        @Dependency(\.breveDatabases) var databases
        self.open = open
        _syncedNotes = FetchAll(QuickOpenNote.untrashed, database: databases.synced)
        _localNotes = FetchAll(QuickOpenNote.untrashed, database: databases.local)
        _syncedFolders = FetchAll(Folder.all, database: databases.synced)
        _localFolders = FetchAll(Folder.all, database: databases.local)
    }

    var body: some View {
        let results = self.results
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                QuickOpenField(
                    text: $query,
                    onMove: { table.move($0) },
                    onSubmit: { table.openSelected() },
                    onCancel: { dismiss() }
                )
            }
            .padding(12)
            Divider()
            if results.isEmpty {
                Text(query.isEmpty ? "No notes yet." : "No note titles match “\(query)”.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                QuickOpenTable(controller: table, rows: rows(for: results))
            }
            Divider()
            Text(query.isEmpty ? "Recently edited · ↑↓ to choose · Return or double-click to open · Esc to close" : "↑↓ to choose · Return or double-click to open · Esc to close")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
        .frame(width: 560, height: 420)
        .onAppear {
            table.onOpen = { note in
                open(note)
                dismiss()
            }
        }
        .onExitCommand { dismiss() }
    }

    private var results: [QuickOpen.Result] {
        QuickOpen.rank(query, notes: syncedNotes.map { (.iCloud, $0) } + localNotes.map { (.local, $0) })
    }

    private func rows(for results: [QuickOpen.Result]) -> [QuickOpenTableController.Row] {
        let synced = QuickOpen.folderPaths(syncedFolders)
        let local = QuickOpen.folderPaths(localFolders)
        return results.map { result in
            QuickOpenTableController.Row(
                note: NoteRef(store: result.store, id: result.note.id),
                title: result.note.title,
                positions: result.positions,
                location: location(of: result, paths: result.store == .iCloud ? synced : local)
            )
        }
    }

    /// "iCloud › Personal › Recipes".
    private func location(of result: QuickOpen.Result, paths: [Folder.ID: String]) -> String {
        let store = String(localized: result.store.title)
        guard let folderID = result.note.folderID, let path = paths[folderID] else { return store }
        return "\(store) › \(path)"
    }
}

/// The search field (also used by the command palette). An `NSTextField`, because its field editor handles ↑ and ↓ itself
/// (moving the cursor to the start or end) before SwiftUI's key handlers see them; the
/// delegate gets those commands first and turns them into moving through the results.
struct QuickOpenField: NSViewRepresentable {
    @Binding var text: String
    var placeholder = String(localized: "Open Note")
    var onMove: (Int) -> Void
    var onSubmit: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .preferredFont(forTextStyle: .title3)
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickOpenField?

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent?.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)): parent?.onMove(1)
            case #selector(NSResponder.moveUp(_:)): parent?.onMove(-1)
            case #selector(NSResponder.insertNewline(_:)): parent?.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): parent?.onCancel()
            default: return false
            }
            return true
        }
    }
}

/// The results list: an `NSTableView`, which owns the selection, so ↑/↓ from the search field,
/// clicks and double-clicks all go through AppKit's own selection handling.
private struct QuickOpenTable: NSViewRepresentable {
    let controller: QuickOpenTableController
    let rows: [QuickOpenTableController.Row]

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 40
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.allowsEmptySelection = false
        // Keep keyboard focus in the search field when a row is clicked.
        table.refusesFirstResponder = true
        let column = NSTableColumn(identifier: .init("note"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = controller
        table.delegate = controller
        table.target = controller
        table.doubleAction = #selector(QuickOpenTableController.doubleClicked)
        controller.table = table

        let scrollView = NSScrollView()
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.contentInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        controller.update(rows)
    }
}

/// Data source, delegate and selection for the Quick Open results table.
final class QuickOpenTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Row: Equatable {
        var note: NoteRef
        var title: String
        /// Matched character offsets in `title`, shown in bold.
        var positions: [Int]
        var location: String
    }

    weak var table: NSTableView?
    var onOpen: (NoteRef) -> Void = { _ in }
    private var rows: [Row] = []

    /// Shows new results, selecting the first (the best match) when they change.
    func update(_ newRows: [Row]) {
        guard newRows != rows, let table else { return }
        rows = newRows
        table.reloadData()
        if !rows.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
    }

    /// Moves the selection up (-1) or down (+1).
    func move(_ delta: Int) {
        guard let table, !rows.isEmpty else { return }
        let row = min(max(table.selectedRow + delta, 0), rows.count - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func openSelected() {
        guard let row = table?.selectedRow, rows.indices.contains(row) else { return }
        onOpen(rows[row].note)
    }

    @objc func doubleClicked() {
        guard let row = table?.clickedRow, rows.indices.contains(row) else { return }
        onOpen(rows[row].note)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        EmphasizedRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("QuickOpenCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? QuickOpenCell ?? QuickOpenCell()
        cell.identifier = identifier
        cell.show(rows[row])
        return cell
    }
}

/// Draws the selection in the accent colour even though the table isn't first responder
/// (keyboard focus stays in the search field).
final class EmphasizedRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }
}

/// A result row: a note icon, the title with matched characters in bold, and its location.
private final class QuickOpenCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let location = NSTextField(labelWithString: "")
    private var row: QuickOpenTableController.Row?

    init() {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        location.font = .preferredFont(forTextStyle: .caption1)
        location.textColor = .secondaryLabelColor
        for label in [title, location] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [title, location])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let stack = NSStackView(views: [icon, text])
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        imageView = icon
        textField = title
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ row: QuickOpenTableController.Row) {
        self.row = row
        location.stringValue = row.location
        updateTitle()
    }

    /// Selected rows use white text on the accent colour.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateTitle() }
    }

    private func updateTitle() {
        guard let row else { return }
        let selected = backgroundStyle == .emphasized
        let color: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        location.textColor = selected ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        imageView?.contentTintColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        let font = NSFont.preferredFont(forTextStyle: .body)
        guard !row.title.isEmpty else {
            title.attributedStringValue = NSAttributedString(
                string: String(localized: "Untitled"),
                attributes: [.font: font, .foregroundColor: selected ? color : NSColor.secondaryLabelColor]
            )
            return
        }
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let matched = Set(row.positions)
        let text = NSMutableAttributedString()
        for (offset, character) in row.title.enumerated() {
            text.append(NSAttributedString(
                string: String(character),
                attributes: [.font: matched.contains(offset) ? bold : font, .foregroundColor: color]
            ))
        }
        title.attributedStringValue = text
    }
}

#Preview(
    traits: .dependencies {
        try $0.bootstrapDatabase()
        try $0.breveDatabases.seedForPreview()
    }
) {
    QuickOpenView { _ in }
}
