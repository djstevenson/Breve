import BreveCore
import Foundation

/// A selectable row in the sidebar: a folder or note in a particular store.
struct SidebarItem: Hashable {
    var store: StoreKind
    var node: TreeNode.ID

    var noteID: Note.ID? {
        if case .note(let id) = node { id } else { nil }
    }

    var folderID: Folder.ID? {
        if case .folder(let id) = node { id } else { nil }
    }
}

// Drag and drop carries sidebar items as plain strings ("breve-item:<store>:<kind>:<uuid>"),
// which avoids declaring a custom exported UTType just for in-app drags.
extension SidebarItem {
    private static let prefix = "breve-item"

    var dragString: String {
        switch node {
        case .folder(let id): "\(Self.prefix):\(store.rawValue):folder:\(id.uuidString)"
        case .note(let id): "\(Self.prefix):\(store.rawValue):note:\(id.uuidString)"
        }
    }

    init?(dragString: String) {
        let parts = dragString.split(separator: ":")
        guard
            parts.count == 4,
            parts[0] == Self.prefix,
            let store = StoreKind(rawValue: String(parts[1])),
            let id = UUID(uuidString: String(parts[3]))
        else { return nil }
        switch parts[2] {
        case "folder": self.init(store: store, node: .folder(id))
        case "note": self.init(store: store, node: .note(id))
        default: return nil
        }
    }
}

extension StoreKind {
    /// The sidebar section title for this store. The synced store is "iCloud" only while
    /// iCloud is what syncs it.
    var title: LocalizedStringResource {
        switch self {
        case .iCloud: AppSync.mode == .iCloud ? "iCloud" : "Synced"
        case .local: "On This Mac"
        }
    }

    /// The other store: where "Move to …" sends items.
    var other: StoreKind {
        switch self {
        case .iCloud: .local
        case .local: .iCloud
        }
    }

    var systemImage: String {
        switch self {
        case .iCloud: "icloud"
        case .local: "desktopcomputer"
        }
    }
}
