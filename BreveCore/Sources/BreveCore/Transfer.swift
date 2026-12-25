import Foundation
import SQLiteData

// Moving notes and folders between the two stores (iCloud ↔ On This Mac). The databases never
// reference each other, so a move copies everything into the destination, then deletes it from
// the source. If anything fails in between, the items exist in both stores: a duplicate, never
// a loss.

public enum Transfer {
  /// What was moved, for updating the selection.
  public struct Moved: Equatable, Sendable {
    public var notes: Set<Note.ID> = []
    public var folders: Set<Folder.ID> = []
  }

  /// Moves notes and folders (with everything inside them) from one store to another, into
  /// `folderID` there (`nil` = the top level).
  ///
  /// Notes take their revisions, tags (matched by name with the destination's tags) and
  /// attachments. Folders take their subfolders and every note inside, including trashed ones.
  /// Notes and folders keep their IDs. Items inside a folder that's also being moved simply
  /// move with it.
  @discardableResult
  public static func move(
    notes noteIDs: Set<Note.ID>,
    folders folderIDs: Set<Folder.ID>,
    from source: any DatabaseWriter,
    to destination: any DatabaseWriter,
    into folderID: Folder.ID?
  ) throws -> Moved {
    let payload = try source.read { db in
      try Payload(notes: noteIDs, folders: folderIDs, into: folderID, db: db)
    }
    guard !payload.isEmpty else { return Moved() }
    try destination.write { db in try payload.insert(db) }
    try source.write { db in try payload.delete(db) }
    return Moved(notes: Set(payload.notes.map(\.id)), folders: Set(payload.folders.map(\.id)))
  }

  /// Everything being moved, read from the source store.
  private struct Payload {
    var folders: [Folder] = []
    var notes: [Note] = []
    var revisions: [NoteRevision] = []
    var attachments: [Attachment] = []
    /// Tag names for each note.
    var tagNames: [Note.ID: [String]] = [:]

    var isEmpty: Bool { folders.isEmpty && notes.isEmpty }

    init(notes noteIDs: Set<Note.ID>, folders folderIDs: Set<Folder.ID>, into destinationFolderID: Folder.ID?, db: Database) throws {
      let allFolders = try Folder.all.fetchAll(db)
      let existing = Set(allFolders.map(\.id))
      // Each requested folder with its subfolders. A folder inside another requested folder
      // comes along with it and keeps its parent.
      var subtree: Set<Folder.ID> = []
      for id in folderIDs where existing.contains(id) {
        subtree.formUnion(Folder.descendantIDs(of: id, in: allFolders).union([id]))
      }
      for folder in allFolders where subtree.contains(folder.id) {
        var copy = folder
        if !subtree.contains(where: { $0 == folder.parentID }) {
          copy.parentID = destinationFolderID
        }
        folders.append(copy)
      }

      let inFolders = subtree.isEmpty ? [] : try Note.where { $0.folderID.in(subtree.map(Optional.some)) }.fetchAll(db)
      let chosen = noteIDs.isEmpty ? [] : try Note.where { $0.id.in(noteIDs) }.fetchAll(db)
      notes = inFolders
      for note in chosen where !inFolders.contains(where: { $0.id == note.id }) {
        var copy = note
        copy.folderID = destinationFolderID
        notes.append(copy)
      }

      let ids = notes.map(\.id)
      revisions = try NoteRevision.where { $0.noteID.in(ids) }.fetchAll(db)
      attachments = try Attachment.where { $0.noteID.in(ids) }.fetchAll(db)
      let links = try NoteTag
        .join(Tag.all) { $0.tagID.eq($1.id) }
        .where { link, _ in link.noteID.in(ids) }
        .select { ($0.noteID, $1.name) }
        .fetchAll(db)
      for (noteID, name) in links {
        tagNames[noteID, default: []].append(name)
      }
    }

    /// Adds everything to the destination store. Upserts, so retrying a move that failed
    /// after this step doesn't fail on rows that are already there.
    func insert(_ db: Database) throws {
      // Parents before children, so the foreign keys hold.
      for folder in folders { try Folder.upsert { folder }.execute(db) }
      for note in notes { try Note.upsert { note }.execute(db) }
      for revision in revisions { try NoteRevision.upsert { revision }.execute(db) }
      for attachment in attachments { try Attachment.upsert { attachment }.execute(db) }
      for (noteID, names) in tagNames {
        for name in names { try Note.addTag(named: name, to: noteID, db: db) }
      }
    }

    /// Deletes everything from the source store. Deleting a note deletes its revisions, tag
    /// links and attachments. Folders are marked for deletion, and go when
    /// `Folder.purgePendingDeletions` runs (see `Folder.trash`).
    func delete(_ db: Database) throws {
      let noteIDs = notes.map(\.id)
      try Note.where { $0.id.in(noteIDs) }.delete().execute(db)
      try Folder.markForDeletion(folders.map(\.id), db: db)
    }
  }
}
