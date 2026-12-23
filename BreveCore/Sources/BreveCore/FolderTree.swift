import Foundation
import SQLiteData

/// The columns of a note the sidebar needs, without loading its body.
@Selection
public nonisolated struct NoteSummary: Hashable, Identifiable, Sendable {
  public let id: Note.ID
  public let folderID: Folder.ID?
  public let title: String
}

extension NoteSummary {
  /// Summaries of every note that isn't in the trash.
  public static var untrashed: Select<NoteSummary, Note, ()> {
    Note
      .where { !$0.isTrashed }
      .select { NoteSummary.Columns(id: $0.id, folderID: $0.folderID, title: $0.title) }
  }
}

/// One row of the sidebar's Files tree.
public enum TreeNode: Hashable, Identifiable, Sendable {
  case folder(Folder, children: [TreeNode])
  case note(NoteSummary)

  public enum ID: Hashable, Sendable {
    case folder(Folder.ID)
    case note(Note.ID)
  }

  public var id: ID {
    switch self {
    case .folder(let folder, _): .folder(folder.id)
    case .note(let note): .note(note.id)
    }
  }

  /// Children for `OutlineGroup`/`List(_:children:)`: an array for folders (even when empty,
  /// so empty folders can still be expanded), `nil` for notes.
  public var children: [TreeNode]? {
    switch self {
    case .folder(_, let children): children
    case .note: nil
    }
  }
}

/// Builds one store's tree: folders first, sorted by name, then notes sorted by title,
/// both using Finder-style ordering (`localizedStandardCompare`).
///
/// Items whose parent folder is missing (which sync could briefly cause) appear at the top level.
public func buildTree(folders: [Folder], notes: [NoteSummary]) -> [TreeNode] {
  let folderIDs = Set(folders.map(\.id))
  let foldersByParent = Dictionary(grouping: folders) { folder in
    folder.parentID.flatMap { folderIDs.contains($0) ? $0 : nil }
  }
  let notesByFolder = Dictionary(grouping: notes) { note in
    note.folderID.flatMap { folderIDs.contains($0) ? $0 : nil }
  }

  // Guards against cycles in synced data, which would otherwise recurse forever.
  var visited: Set<Folder.ID> = []

  func nodes(in parentID: Folder.ID?) -> [TreeNode] {
    let childFolders = (foldersByParent[parentID] ?? [])
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      .filter { visited.insert($0.id).inserted }
      .map { TreeNode.folder($0, children: nodes(in: $0.id)) }
    let childNotes = (notesByFolder[parentID] ?? [])
      .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
      .map(TreeNode.note)
    return childFolders + childNotes
  }

  return nodes(in: nil)
}
