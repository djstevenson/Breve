import AppKit
import BreveCore
import SwiftUI

/// Reads commands from the menu bar, and runs them, for the command palette (⇧⌘P).
@MainActor
enum MenuCommands {
    /// The palette's own menu item, which it leaves out.
    static let paletteTitle = String(localized: "Command Palette…")

    /// Every menu command that can run now, in menu order. Call this while the window the
    /// command should act on is key, so enabled states reflect its focus (editor, sidebar).
    static func collect() -> [PaletteCommand] {
        guard let mainMenu = NSApp.mainMenu else { return [] }
        var commands: [PaletteCommand] = []
        for item in mainMenu.items where !item.isHidden {
            guard let menu = item.submenu else { continue }
            collect(from: menu, path: [title(of: item)], into: &commands)
        }
        return commands
    }

    private static func collect(from menu: NSMenu, path: [String], into commands: inout [PaletteCommand]) {
        refresh(menu)
        for item in menu.items {
            guard !item.isSeparatorItem, !item.isHidden, item.isEnabled, !item.title.isEmpty else { continue }
            if let submenu = item.submenu {
                guard submenu !== NSApp.servicesMenu else { continue }
                collect(from: submenu, path: path + [item.title], into: &commands)
            } else if item.title != paletteTitle {
                commands.append(PaletteCommand(title: item.title, menu: path, shortcut: shortcut(of: item)))
            }
        }
    }

    /// Runs the command if it's still in the menus and enabled. Returns whether it ran.
    @discardableResult
    static func perform(_ command: PaletteCommand) -> Bool {
        guard let first = command.menu.first,
              let top = NSApp.mainMenu?.items.first(where: { title(of: $0) == first }),
              var menu = top.submenu
        else { return false }
        for name in command.menu.dropFirst() {
            guard let submenu = menu.items.first(where: { $0.title == name })?.submenu else { return false }
            menu = submenu
        }
        refresh(menu)
        guard let index = menu.items.firstIndex(where: { $0.title == command.title && $0.submenu == nil }),
              menu.items[index].isEnabled
        else { return false }
        menu.performActionForItem(at: index)
        return true
    }

    /// Brings a menu's items and enabled states up to date, as opening it would.
    private static func refresh(_ menu: NSMenu) {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
    }

    /// A top-level menu's name; the application menu's item has no title of its own.
    private static func title(of item: NSMenuItem) -> String {
        if !item.title.isEmpty { return item.title }
        if let title = item.submenu?.title, !title.isEmpty { return title }
        return ProcessInfo.processInfo.processName
    }

    /// The shortcut as menus show it: ⌃⌥⇧⌘ then the key.
    static func shortcut(of item: NSMenuItem) -> String {
        let key = item.keyEquivalent
        guard !key.isEmpty else { return "" }
        var modifiers = item.keyEquivalentModifierMask
        // An uppercase key equivalent implies Shift.
        if key.count == 1, key != key.lowercased() { modifiers.insert(.shift) }
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + keyName(key)
    }

    private static func keyName(_ key: String) -> String {
        guard let scalar = key.unicodeScalars.first else { return key }
        switch Int(scalar.value) {
        case 0x0D, 0x03: return "↩"
        case 0x09: return "⇥"
        case 0x08, 0x7F: return "⌫"
        case 0x1B: return "⎋"
        case 0x20: return String(localized: "Space")
        case NSUpArrowFunctionKey: return "↑"
        case NSDownArrowFunctionKey: return "↓"
        case NSLeftArrowFunctionKey: return "←"
        case NSRightArrowFunctionKey: return "→"
        case NSDeleteFunctionKey: return "⌦"
        case NSHomeFunctionKey: return "↖"
        case NSEndFunctionKey: return "↘"
        case NSPageUpFunctionKey: return "⇞"
        case NSPageDownFunctionKey: return "⇟"
        case NSF1FunctionKey...NSF35FunctionKey: return "F\(Int(scalar.value) - NSF1FunctionKey + 1)"
        default: return key.uppercased()
        }
    }
}

// Opening the palette and running the chosen command.
extension WindowModel {
    private static let recentsKey = "CommandPaletteRecents"

    /// Commands run from the palette, most recent first.
    static var paletteRecents: [String] {
        get { UserDefaults.standard.stringArray(forKey: recentsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: recentsKey) }
    }

    /// Reads the menus now, while this window's focus decides what's enabled, then opens the
    /// palette.
    func showCommandPalette() {
        paletteCommands = MenuCommands.collect()
    }

    /// Called by the palette: run `command` once the sheet has gone.
    func choosePaletteCommand(_ command: PaletteCommand) {
        pendingPaletteCommand = command
        paletteCommands = nil
    }

    /// Runs the chosen command after the palette closes, so it acts on the window rather than
    /// the sheet.
    func runPendingPaletteCommand() {
        guard let command = pendingPaletteCommand else { return }
        pendingPaletteCommand = nil
        Self.paletteRecents = CommandPalette.noting(command.id, in: Self.paletteRecents)
        DispatchQueue.main.async {
            if !MenuCommands.perform(command) { NSSound.beep() }
        }
    }
}

/// The command palette (⇧⌘P): type part of a command's name, then Return to run it.
struct CommandPaletteView: View {
    let commands: [PaletteCommand]
    var run: (PaletteCommand) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var recents = WindowModel.paletteRecents
    @State private var table = CommandPaletteTableController()

    var body: some View {
        let results = CommandPalette.rank(query, commands: commands, recents: recents)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "command")
                    .foregroundStyle(.secondary)
                QuickOpenField(
                    text: $query,
                    placeholder: String(localized: "Run Command"),
                    onMove: { table.move($0) },
                    onSubmit: { table.runSelected() },
                    onCancel: { dismiss() }
                )
            }
            .padding(12)
            Divider()
            if results.isEmpty {
                Text("No commands match “\(query)”.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CommandPaletteTable(controller: table, results: results)
            }
            Divider()
            Text(query.isEmpty && !recents.isEmpty ? "Recently used first · ↑↓ to choose · Return to run · Esc to close" : "↑↓ to choose · Return or double-click to run · Esc to close")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
        .frame(width: 560, height: 420)
        .onAppear { table.onRun = run }
        .onExitCommand { dismiss() }
    }
}

/// The results list, an `NSTableView` like Quick Open's.
private struct CommandPaletteTable: NSViewRepresentable {
    let controller: CommandPaletteTableController
    let results: [CommandPalette.Result]

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.allowsEmptySelection = false
        // Keep keyboard focus in the search field when a row is clicked.
        table.refusesFirstResponder = true
        let column = NSTableColumn(identifier: .init("command"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = controller
        table.delegate = controller
        table.target = controller
        table.doubleAction = #selector(CommandPaletteTableController.doubleClicked)
        controller.table = table

        let scrollView = NSScrollView()
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.contentInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        controller.update(results)
    }
}

final class CommandPaletteTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    weak var table: NSTableView?
    var onRun: (PaletteCommand) -> Void = { _ in }
    private var results: [CommandPalette.Result] = []

    /// Shows new results, selecting the first (the best match) when they change.
    func update(_ newResults: [CommandPalette.Result]) {
        guard newResults != results, let table else { return }
        results = newResults
        table.reloadData()
        if !results.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
    }

    /// Moves the selection up (-1) or down (+1).
    func move(_ delta: Int) {
        guard let table, !results.isEmpty else { return }
        let row = min(max(table.selectedRow + delta, 0), results.count - 1)
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func runSelected() {
        guard let row = table?.selectedRow, results.indices.contains(row) else { return }
        onRun(results[row].command)
    }

    @objc func doubleClicked() {
        guard let row = table?.clickedRow, results.indices.contains(row) else { return }
        onRun(results[row].command)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        EmphasizedRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("CommandCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? CommandCell ?? CommandCell()
        cell.identifier = identifier
        cell.show(results[row])
        return cell
    }
}

/// A row: the title with matched characters in bold, its menu in grey, and the shortcut.
private final class CommandCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let menuLabel = NSTextField(labelWithString: "")
    private let shortcut = NSTextField(labelWithString: "")
    private var result: CommandPalette.Result?

    init() {
        super.init(frame: .zero)
        for label in [title, menuLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        shortcut.setContentCompressionResistancePriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [title, menuLabel, spacer, shortcut])
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        textField = title
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ result: CommandPalette.Result) {
        self.result = result
        menuLabel.stringValue = result.command.menu.joined(separator: " › ")
        shortcut.stringValue = result.command.shortcut
        updateText()
    }

    /// Selected rows use white text on the accent colour.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateText() }
    }

    private func updateText() {
        guard let result else { return }
        let selected = backgroundStyle == .emphasized
        let color: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        let secondary: NSColor = selected ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
        menuLabel.textColor = secondary
        shortcut.textColor = secondary
        let font = NSFont.preferredFont(forTextStyle: .body)
        let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let matched = Set(result.positions)
        let text = NSMutableAttributedString()
        for (offset, character) in result.command.title.enumerated() {
            text.append(NSAttributedString(
                string: String(character),
                attributes: [.font: matched.contains(offset) ? bold : font, .foregroundColor: color]
            ))
        }
        title.attributedStringValue = text
        menuLabel.font = .preferredFont(forTextStyle: .callout)
        shortcut.font = .preferredFont(forTextStyle: .body)
    }
}
