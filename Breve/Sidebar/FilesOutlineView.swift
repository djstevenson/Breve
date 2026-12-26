import AppKit
import BreveCore
import SwiftUI

/// One store's section of the Files tree.
struct OutlineSection: Equatable {
    var store: StoreKind
    var tree: [TreeNode]
    /// The store's trashed notes, most recently trashed first.
    var trash: [TrashedNote] = []
}

/// What the outline asks its owner to do. Implemented by `WindowModel`.
struct FilesOutlineActions {
    var newNote: () -> Void
    var newFolder: () -> Void
    var rename: (_ store: StoreKind, _ folderID: Folder.ID, _ name: String) -> Void
    var trash: (Set<SidebarItem>) -> Void
    /// Note › Add Tag… for the selected notes.
    var addTag: () -> Void
    /// Moves dragged items (encoded with `SidebarItem.dragString`) into a folder or a store's
    /// top level. Returns whether anything moved.
    var move: (_ dragStrings: [String], _ folderID: Folder.ID?, _ store: StoreKind) -> Bool
    /// Moves items to the top level of the other store.
    var moveToOtherStore: (Set<SidebarItem>) -> Void
    /// Takes trashed notes out of the trash.
    var putBack: (Set<NoteRef>) -> Void
    /// Deletes trashed notes for good (the outline has already asked).
    var deleteImmediately: (Set<NoteRef>) -> Void
    /// Deletes everything in a store's trash (the outline has already asked).
    var emptyTrash: (StoreKind) -> Void
    /// Exports the selected notes and folders as Markdown files.
    var export: () -> Void
}

/// The Files tree, built on `NSOutlineView` for native drag and drop (one drop system with the
/// standard drop-on-folder highlight), inline renaming, and keyboard handling.
struct FilesOutlineView: NSViewRepresentable {
    var sections: [OutlineSection]
    @Binding var selection: Set<SidebarItem>
    /// Set to a folder to start renaming it inline; cleared once editing begins.
    @Binding var renameRequest: WindowModel.RenameRequest?
    var actions: FilesOutlineActions

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = SidebarOutlineView()
        outline.style = .sourceList
        outline.headerView = nil
        outline.floatsGroupRows = false
        outline.allowsMultipleSelection = true
        outline.autoresizesOutlineColumn = true
        let column = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column

        outline.registerForDraggedTypes([.breveSidebarItem])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)

        let coordinator = context.coordinator
        outline.dataSource = coordinator
        outline.delegate = coordinator
        outline.menu = coordinator.makeMenu()
        outline.onDelete = { [weak coordinator] in coordinator?.deleteSelection() }
        outline.onReturn = { [weak coordinator] in coordinator?.renameSelectedFolder() }
        coordinator.outline = outline

        let scrollView = NSScrollView()
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.update(sections: sections)
        coordinator.syncSelection(selection)
        if let request = renameRequest {
            coordinator.beginRenaming(store: request.store, folderID: request.folderID)
            // Clear after this update pass; mutating a binding during an update isn't allowed.
            Task { @MainActor in renameRequest = nil }
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate,
        NSTextFieldDelegate
    {
        var parent: FilesOutlineView?
        weak var outline: SidebarOutlineView?

        private var roots: [OutlineNode] = []
        /// Nodes by key, reused across updates so the outline keeps its expansion state.
        private var nodes: [OutlineNode.Key: OutlineNode] = [:]
        private var expanded: Set<OutlineNode.Key> = []
        private var lastSections: [OutlineSection] = []
        private var pendingSections: [OutlineSection]?
        /// True while selection is being changed programmatically, so it isn't echoed back.
        private var isSyncingSelection = false
        private var editingNode: OutlineNode?
        /// A rename requested for a folder that isn't in the tree yet (e.g. just created, and the
        /// database observation hasn't delivered it). Retried after each update.
        private var pendingRename: (store: StoreKind, folderID: Folder.ID)?

        // MARK: Updating

        func update(sections: [OutlineSection]) {
            guard sections != lastSections else { return }
            // Reloading would end an inline rename; apply the change when editing finishes.
            guard editingNode == nil else {
                pendingSections = sections
                return
            }
            lastSections = sections

            var seen: [OutlineNode.Key: OutlineNode] = [:]
            func node(for key: OutlineNode.Key, kind: OutlineNode.Kind, parent: OutlineNode?) -> OutlineNode {
                let node = nodes[key] ?? OutlineNode(key: key, kind: kind)
                node.kind = kind
                node.parent = parent
                seen[key] = node
                return node
            }
            func build(_ trees: [TreeNode], store: StoreKind, parent: OutlineNode) -> [OutlineNode] {
                trees.map { tree in
                    let item = SidebarItem(store: store, node: tree.id)
                    switch tree {
                    case .folder(let folder, let children):
                        let folderNode = node(for: .item(item), kind: .folder(store, folder), parent: parent)
                        folderNode.children = build(children, store: store, parent: folderNode)
                        return folderNode
                    case .note(let note):
                        let noteNode = node(for: .item(item), kind: .note(store, note), parent: parent)
                        noteNode.children = []
                        return noteNode
                    }
                }
            }

            func buildTrash(_ section: OutlineSection, parent: OutlineNode) -> OutlineNode {
                let trashNode = node(
                    for: .trash(section.store),
                    kind: .trash(section.store, count: section.trash.count),
                    parent: parent
                )
                trashNode.children = section.trash.compactMap { note in
                    let key = OutlineNode.Key.item(SidebarItem(store: section.store, node: .note(note.id)))
                    // Just put back or trashed: the two observations can briefly disagree.
                    guard seen[key] == nil else { return nil }
                    let noteNode = node(for: key, kind: .trashedNote(section.store, note), parent: trashNode)
                    noteNode.children = []
                    return noteNode
                }
                return trashNode
            }

            roots = sections.map { section in
                let sectionNode = node(for: .section(section.store), kind: .section(section.store), parent: nil)
                sectionNode.children = build(section.tree, store: section.store, parent: sectionNode)
                    + [buildTrash(section, parent: sectionNode)]
                return sectionNode
            }
            nodes = seen
            expanded.formIntersection(seen.keys)

            guard let outline else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false }
            outline.reloadData()
            for root in roots {
                outline.expandItem(root)
            }
            restoreExpansion(of: roots, in: outline)
            syncSelection(parent?.selection ?? [], force: true)
            if let pendingRename {
                beginRenaming(store: pendingRename.store, folderID: pendingRename.folderID)
            }
        }

        private func restoreExpansion(of nodes: [OutlineNode], in outline: NSOutlineView) {
            for node in nodes where expanded.contains(node.key) {
                outline.expandItem(node)
                restoreExpansion(of: node.children, in: outline)
            }
            for node in nodes where node.isSection {
                restoreExpansion(of: node.children, in: outline)
            }
        }

        // MARK: Selection

        /// The items whose rows are selected.
        private func selectedItems(in outline: NSOutlineView) -> Set<SidebarItem> {
            Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? OutlineNode)?.sidebarItem })
        }

        func syncSelection(_ selection: Set<SidebarItem>, force: Bool = false) {
            guard let outline else { return }
            guard force || selectedItems(in: outline) != selection else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false }

            let selectedNodes = selection.compactMap { nodes[.item($0)] }
            for node in selectedNodes {
                reveal(node, in: outline)
            }
            let rows = IndexSet(selectedNodes.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
            outline.selectRowIndexes(rows, byExtendingSelection: false)
            if let first = rows.first {
                outline.scrollRowToVisible(first)
            }
        }

        /// Expands every ancestor of `node` so it has a row.
        private func reveal(_ node: OutlineNode, in outline: NSOutlineView) {
            var ancestors: [OutlineNode] = []
            var current = node.parent
            while let ancestor = current {
                ancestors.append(ancestor)
                current = ancestor.parent
            }
            for ancestor in ancestors.reversed() {
                outline.expandItem(ancestor)
                if !ancestor.isSection { expanded.insert(ancestor.key) }
            }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let outline else { return }
            let items = selectedItems(in: outline)
            if parent?.selection != items {
                parent?.selection = items
            }
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            (item as? OutlineNode)?.sidebarItem != nil
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            if let node = notification.userInfo?["NSObject"] as? OutlineNode, !node.isSection {
                expanded.insert(node.key)
            }
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            if let node = notification.userInfo?["NSObject"] as? OutlineNode {
                expanded.remove(node.key)
            }
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            (item as? OutlineNode)?.children.count ?? roots.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            (item as? OutlineNode)?.children[index] ?? roots[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? OutlineNode else { return false }
            // Folders are expandable even when empty, so it's clear they can hold notes.
            if case .trash = node.kind { return !node.children.isEmpty }
            return node.isSection || node.isFolder
        }

        func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
            (item as? OutlineNode)?.isSection ?? false
        }

        // MARK: Cells

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? OutlineNode else { return nil }
            switch node.kind {
            case .section(let store):
                let cell = headerCell(in: outlineView)
                cell.textField?.stringValue = String(localized: store.title)
                return cell
            case .folder(_, let folder):
                let cell = itemCell(in: outlineView)
                cell.textField?.stringValue = folder.name
                cell.textField?.textColor = .labelColor
                cell.imageView?.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                return cell
            case .note(_, let note):
                let cell = itemCell(in: outlineView)
                if note.title.isEmpty {
                    cell.textField?.stringValue = String(localized: "Untitled")
                    cell.textField?.textColor = .secondaryLabelColor
                } else {
                    cell.textField?.stringValue = note.title
                    cell.textField?.textColor = .labelColor
                }
                cell.imageView?.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
                return cell
            case .trash(_, let count):
                let cell = itemCell(in: outlineView)
                cell.textField?.stringValue = String(localized: "Trash")
                cell.textField?.textColor = .labelColor
                cell.imageView?.image = NSImage(systemSymbolName: count == 0 ? "trash" : "trash.fill", accessibilityDescription: nil)
                cell.detail.stringValue = count == 0 ? "" : count.formatted()
                return cell
            case .trashedNote(_, let note):
                let cell = itemCell(in: outlineView)
                cell.textField?.stringValue = note.title.isEmpty ? String(localized: "Untitled") : note.title
                cell.textField?.textColor = .secondaryLabelColor
                cell.imageView?.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
                let days = Note.daysLeftInTrash(trashedAt: note.trashedAt)
                cell.detail.stringValue = days == 0
                    ? String(localized: "Soon")
                    : String(AttributedString(localized: "^[\(days) day](inflect: true)").characters)
                cell.toolTip = String(localized: "Deleted for good in \(days) days")
                return cell
            }
        }

        private func headerCell(in outlineView: NSOutlineView) -> NSTableCellView {
            let identifier = NSUserInterfaceItemIdentifier("header")
            if let cell = outlineView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView {
                return cell
            }
            let cell = NSTableCellView()
            cell.identifier = identifier
            let text = NSTextField(labelWithString: "")
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        private func itemCell(in outlineView: NSOutlineView) -> ItemCellView {
            let identifier = NSUserInterfaceItemIdentifier("item")
            if let cell = outlineView.makeView(withIdentifier: identifier, owner: nil) as? ItemCellView {
                cell.detail.stringValue = ""
                cell.toolTip = nil
                return cell
            }
            let cell = ItemCellView()
            cell.identifier = identifier
            let image = NSImageView()
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingTail
            text.delegate = self
            text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let detail = cell.detail
            detail.textColor = .secondaryLabelColor
            detail.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            detail.setContentHuggingPriority(.required, for: .horizontal)
            detail.setContentCompressionResistancePriority(.required, for: .horizontal)
            for view in [image, text, detail] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(view)
            }
            cell.imageView = image
            cell.textField = text
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
                text.trailingAnchor.constraint(equalTo: detail.leadingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                detail.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                detail.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        // MARK: Drag and drop

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
            // Trashed notes stay put: Put Back takes them out.
            guard let node = item as? OutlineNode, !node.isInTrash, let sidebarItem = node.sidebarItem else { return nil }
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(sidebarItem.dragString, forType: .breveSidebarItem)
            return pasteboardItem
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            validateDrop info: any NSDraggingInfo,
            proposedItem item: Any?,
            proposedChildIndex index: Int
        ) -> NSDragOperation {
            // Items are sorted by name, so drops always go *onto* a folder or section header,
            // never between rows. Retarget anything else to the containing folder or section.
            guard var target = item as? OutlineNode, !target.isInTrash else { return [] }
            if target.isNote, let container = target.parent {
                target = container
            }
            let dragged = draggedItems(info)
            guard !dragged.isEmpty, dragged.allSatisfy({ isValidMove($0, onto: target) }) else { return [] }
            outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
            return .move
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            acceptDrop info: any NSDraggingInfo,
            item: Any?,
            childIndex index: Int
        ) -> Bool {
            guard let target = item as? OutlineNode, let store = target.store else { return false }
            let dragged = draggedItems(info)
            let strings = dragged.map(\.dragString)
            let folderID = target.folderID
            guard dragged.contains(where: { $0.store != store }) else {
                return parent?.actions.move(strings, folderID, store) ?? false
            }
            confirmMove(of: dragged, to: store) { [weak self] in
                _ = self?.parent?.actions.move(strings, folderID, store)
            }
            return true
        }

        /// Moving to This Mac removes items from iCloud and the user's other Macs, so it asks
        /// first. Moving to iCloud just goes ahead.
        private func confirmMove(of items: [SidebarItem], to store: StoreKind, then move: @escaping () -> Void) {
            guard store == .local, let window = outline?.window else {
                move()
                return
            }
            let alert = NSAlert()
            alert.messageText = items.count == 1
                ? String(localized: "Move this item to On This Mac?")
                : String(localized: "Move \(items.count) items to On This Mac?")
            alert.informativeText = String(localized: "Folders move with everything in them. Items on this Mac are removed from iCloud and from your other Macs.")
            alert.addButton(withTitle: String(localized: "Move"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { move() }
            }
        }

        private func draggedItems(_ info: any NSDraggingInfo) -> [SidebarItem] {
            (info.draggingPasteboard.pasteboardItems ?? [])
                .compactMap { $0.string(forType: .breveSidebarItem) }
                .compactMap { SidebarItem(dragString: $0) }
        }

        /// Anywhere in the other store (the item moves there). In the same store, not onto the
        /// item's own container (a no-op), and a folder can't go inside itself or a descendant.
        private func isValidMove(_ item: SidebarItem, onto target: OutlineNode) -> Bool {
            guard let store = target.store else { return false }
            if store != item.store { return true }
            guard let draggedNode = nodes[.item(item)] else { return false }
            if draggedNode.parent === target { return false }
            var ancestor: OutlineNode? = target
            while let current = ancestor {
                if current === draggedNode { return false }
                ancestor = current.parent
            }
            return true
        }

        // MARK: Keyboard

        /// Whether `item` is a note in the trash.
        private func isTrashed(_ item: SidebarItem) -> Bool {
            nodes[.item(item)]?.isInTrash ?? false
        }

        /// The selected items that aren't in the trash.
        private var liveSelection: Set<SidebarItem> {
            (parent?.selection ?? []).filter { !isTrashed($0) }
        }

        /// The selected notes that are in the trash.
        private var trashedSelection: Set<NoteRef> {
            Set((parent?.selection ?? []).filter(isTrashed).compactMap(\.noteRef))
        }

        /// Delete key: moves the selection to the trash, or, for notes already there, offers
        /// to delete them for good.
        func deleteSelection() {
            if liveSelection.isEmpty {
                confirmDeleteImmediately()
            } else {
                trashSelection()
            }
        }

        func trashSelection() {
            let items = liveSelection
            guard !items.isEmpty else { return }
            parent?.actions.trash(items)
        }

        private func confirmDeleteImmediately() {
            let notes = trashedSelection
            guard !notes.isEmpty, let window = outline?.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = notes.count == 1
                ? String(localized: "Delete this note immediately?")
                : String(localized: "Delete \(notes.count) notes immediately?")
            alert.informativeText = String(localized: "You can't undo this.")
            alert.addButton(withTitle: String(localized: "Delete")).hasDestructiveAction = true
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.parent?.actions.deleteImmediately(notes) }
            }
        }

        private func confirmEmptyTrash(in store: StoreKind, count: Int) {
            guard count > 0, let window = outline?.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Delete the \(count) notes in the \(String(localized: store.title)) Trash?")
            alert.informativeText = String(localized: "You can't undo this.")
            alert.addButton(withTitle: String(localized: "Empty Trash")).hasDestructiveAction = true
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.parent?.actions.emptyTrash(store) }
            }
        }

        /// The selected folder, when it's the only thing selected.
        private var singleSelectedFolder: (store: StoreKind, id: Folder.ID)? {
            guard let items = parent?.selection, items.count == 1, let item = items.first,
                let folderID = item.folderID
            else { return nil }
            return (item.store, folderID)
        }

        func renameSelectedFolder() {
            guard let folder = singleSelectedFolder else { return }
            beginRenaming(store: folder.store, folderID: folder.id)
        }

        // MARK: Inline rename

        func beginRenaming(store: StoreKind, folderID: Folder.ID) {
            guard let outline else { return }
            guard let node = nodes[.item(SidebarItem(store: store, node: .folder(folderID)))] else {
                pendingRename = (store, folderID)
                return
            }
            pendingRename = nil
            reveal(node, in: outline)
            let row = outline.row(forItem: node)
            guard
                row >= 0,
                let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
                let textField = cell.textField
            else { return }
            editingNode = node
            textField.isEditable = true
            outline.window?.makeFirstResponder(textField)
            textField.currentEditor()?.selectAll(nil)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Escape cancels the rename and restores the old name.
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            if case .folder(_, let folder) = editingNode?.kind {
                (control as? NSTextField)?.stringValue = folder.name
            }
            editingNode = nil
            outline?.window?.makeFirstResponder(outline)
            return true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let textField = notification.object as? NSTextField else { return }
            textField.isEditable = false
            if let node = editingNode, case .folder(let store, let folder) = node.kind {
                let name = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if name.isEmpty {
                    textField.stringValue = folder.name
                } else if name != folder.name {
                    parent?.actions.rename(store, folder.id, name)
                }
            }
            editingNode = nil
            if let pending = pendingSections {
                pendingSections = nil
                update(sections: pending)
            }
        }

        // MARK: Context menu

        func makeMenu() -> NSMenu {
            let menu = NSMenu()
            menu.delegate = self
            return menu
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outline else { return }
            // Right-clicking a row outside the selection selects just that row, so the menu
            // (and New Note/Folder) act on it. Right-clicking within a multiple selection keeps
            // it, so Add Tag… and Move to Trash act on every selected item.
            let clicked = outline.clickedRow >= 0 ? outline.item(atRow: outline.clickedRow) as? OutlineNode : nil
            if let clicked, clicked.sidebarItem != nil, !outline.selectedRowIndexes.contains(outline.clickedRow) {
                outline.selectRowIndexes([outline.clickedRow], byExtendingSelection: false)
            }

            switch clicked?.kind {
            case .trash(let store, let count):
                let item = menu.addItem(withTitle: String(localized: "Empty Trash…"), action: #selector(emptyTrash(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = TrashMenuTarget(store: store, count: count)
                item.isEnabled = count > 0
                menu.autoenablesItems = false
                return
            case .trashedNote:
                menu.addItem(withTitle: String(localized: "Put Back"), action: #selector(putBack), keyEquivalent: "")
                    .target = self
                menu.addItem(withTitle: String(localized: "Delete Immediately…"), action: #selector(deleteImmediately), keyEquivalent: "")
                    .target = self
                return
            default:
                menu.autoenablesItems = true
            }

            menu.addItem(withTitle: String(localized: "New Note"), action: #selector(newNote), keyEquivalent: "")
                .target = self
            menu.addItem(withTitle: String(localized: "New Folder"), action: #selector(newFolder), keyEquivalent: "")
                .target = self
            guard let clicked, !clicked.isSection, !liveSelection.isEmpty else { return }
            menu.addItem(.separator())
            if singleSelectedFolder != nil {
                menu.addItem(withTitle: String(localized: "Rename…"), action: #selector(rename), keyEquivalent: "")
                    .target = self
            }
            if liveSelection.contains(where: { $0.noteID != nil }) {
                menu.addItem(withTitle: String(localized: "Add Tag…"), action: #selector(addTag), keyEquivalent: "")
                    .target = self
            }
            let stores = Set(liveSelection.map(\.store))
            if stores.contains(.local) {
                menu.addItem(withTitle: String(localized: "Move to iCloud"), action: #selector(moveToICloud), keyEquivalent: "")
                    .target = self
            }
            if stores.contains(.iCloud) {
                menu.addItem(withTitle: String(localized: "Move to This Mac"), action: #selector(moveToThisMac), keyEquivalent: "")
                    .target = self
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Export…"), action: #selector(export), keyEquivalent: "")
                .target = self
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Move to Trash"), action: #selector(trash), keyEquivalent: "")
                .target = self
        }

        @objc private func moveToICloud() { moveSelection(from: .local) }
        @objc private func moveToThisMac() { moveSelection(from: .iCloud) }

        /// Moves the selected items in `store` to the top level of the other store.
        private func moveSelection(from store: StoreKind) {
            let items = liveSelection.filter { $0.store == store }
            guard !items.isEmpty else { return }
            confirmMove(of: Array(items), to: store.other) { [weak self] in
                self?.parent?.actions.moveToOtherStore(items)
            }
        }

        @objc private func newNote() { parent?.actions.newNote() }
        @objc private func newFolder() { parent?.actions.newFolder() }
        @objc private func rename() { renameSelectedFolder() }
        @objc private func trash() { trashSelection() }
        @objc private func addTag() { parent?.actions.addTag() }
        @objc private func export() { parent?.actions.export() }
        @objc private func putBack() { parent?.actions.putBack(trashedSelection) }
        @objc private func deleteImmediately() { confirmDeleteImmediately() }
        @objc private func emptyTrash(_ sender: NSMenuItem) {
            guard let target = sender.representedObject as? TrashMenuTarget else { return }
            confirmEmptyTrash(in: target.store, count: target.count)
        }
    }
}

/// The Trash a context menu's Empty Trash… item is for.
private final class TrashMenuTarget: NSObject {
    let store: StoreKind
    let count: Int

    init(store: StoreKind, count: Int) {
        self.store = store
        self.count = count
    }
}

/// A folder, note or Trash row: an icon, the name, and a detail (a count, or days left) on
/// the right.
final class ItemCellView: NSTableCellView {
    let detail = NSTextField(labelWithString: "")
}

// MARK: - Outline nodes

/// A row in the outline. A class because `NSOutlineView` tracks items by object identity.
final class OutlineNode: NSObject {
    enum Key: Hashable {
        case section(StoreKind)
        case trash(StoreKind)
        case item(SidebarItem)
    }

    enum Kind {
        case section(StoreKind)
        case folder(StoreKind, Folder)
        case note(StoreKind, NoteSummary)
        /// A store's Trash, holding its trashed notes.
        case trash(StoreKind, count: Int)
        case trashedNote(StoreKind, TrashedNote)
    }

    let key: Key
    var kind: Kind
    var children: [OutlineNode] = []
    weak var parent: OutlineNode?

    init(key: Key, kind: Kind) {
        self.key = key
        self.kind = kind
    }

    var isSection: Bool { if case .section = kind { true } else { false } }
    var isFolder: Bool { if case .folder = kind { true } else { false } }
    var isNote: Bool { if case .note = kind { true } else { false } }
    /// The Trash row, or a note in it.
    var isInTrash: Bool {
        switch kind {
        case .trash, .trashedNote: true
        default: false
        }
    }

    var store: StoreKind? {
        switch kind {
        case .section(let store), .folder(let store, _), .note(let store, _), .trash(let store, _),
            .trashedNote(let store, _):
            store
        }
    }

    /// The folder this node represents as a drop target (`nil` for a section = top level).
    var folderID: Folder.ID? {
        if case .folder(_, let folder) = kind { folder.id } else { nil }
    }

    var sidebarItem: SidebarItem? {
        if case .item(let item) = key { item } else { nil }
    }
}

/// The outline view, with Delete (trash) and Return (rename folder) keys.
final class SidebarOutlineView: NSOutlineView {
    var onDelete: (() -> Void)?
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: onDelete?()  // Delete, Forward Delete
        case 36, 76: onReturn?()  // Return, Enter
        default: super.keyDown(with: event)
        }
    }
}

extension NSPasteboard.PasteboardType {
    /// Sidebar items being dragged within Breve.
    static let breveSidebarItem = NSPasteboard.PasteboardType("com.ytfc.breve.sidebar-item")
}
