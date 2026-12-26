import Foundation
import SQLiteData

/// Errors from BreveCore operations that the UI should show to the user.
public enum BreveError: Error, Equatable, Sendable {
  /// A folder can't be moved into itself or one of its descendants.
  case folderMoveWouldCreateCycle
}

// All operations take a `Database` so callers choose the store and transaction:
//
//     try await databases[.iCloud].write { db in try Note.create(in: folderID, db: db) }

extension Note {
  /// Creates a note. Its title is derived from `body`.
  ///
  /// - Parameters:
  ///   - now: The creation date.
  ///   - modifiedAt: The modification date, if not `now` (e.g. when importing).
  @discardableResult
  public static func create(
    in folderID: Folder.ID?,
    body: String = "",
    id: UUID = UUID(),
    now: Date = Date(),
    modifiedAt: Date? = nil,
    db: Database
  ) throws -> Note {
    let note = Note(
      id: id,
      folderID: folderID,
      title: deriveTitle(from: body),
      body: body,
      createdAt: now,
      modifiedAt: modifiedAt ?? now
    )
    try Note.insert { note }.execute(db)
    return note
  }

  /// Saves a new body, re-deriving the title. Does nothing if the body hasn't changed,
  /// so that redundant saves don't bump `modifiedAt` (or, later, trigger a sync upload).
  public static func updateBody(_ id: Note.ID, to body: String, now: Date = Date(), db: Database) throws {
    try Note
      .find(id)
      .where { $0.body.neq(body) }
      .update {
        $0.body = body
        $0.title = deriveTitle(from: body)
        $0.modifiedAt = now
      }
      .execute(db)
  }

  /// Saves an edit the user made starting from `base`, the text the editor last loaded or saved.
  ///
  /// If the note's text has changed since then (synced from another Mac, or saved by another
  /// window), that text is first recorded as a revision named `replacedChangeName`, so it can
  /// be recovered from History. The edit is then saved: it's the newest change, so it wins.
  ///
  /// - Returns: `true` if the note had changed since `base`.
  @discardableResult
  public static func saveEdit(
    _ id: Note.ID,
    text: String,
    base: String,
    replacedChangeName: String,
    now: Date = Date(),
    db: Database
  ) throws -> Bool {
    guard let current = try Note.find(id).select(\.body).fetchOne(db) else { return false }
    let changedElsewhere = current != base && current != text
    if changedElsewhere {
      try NoteRevision.recordIfChanged(noteID: id, deviceName: replacedChangeName, now: now, db: db)
    }
    try updateBody(id, to: text, now: now, db: db)
    return changedElsewhere
  }

  /// Moves a note to another folder in the same store (`nil` = top level).
  public static func move(_ id: Note.ID, to folderID: Folder.ID?, db: Database) throws {
    try Note.find(id).update { $0.folderID = folderID }.execute(db)
  }

  /// Moves a note to the trash. Trashed notes keep their folder so they can be put back.
  public static func trash(_ id: Note.ID, now: Date = Date(), db: Database) throws {
    try Note
      .find(id)
      .where { !$0.isTrashed }
      .update {
        $0.isTrashed = true
        $0.trashedAt = #bind(now)
        $0.modifiedAt = now
      }
      .execute(db)
  }
}

extension Folder {
  /// Creates a folder (`parentID == nil` = top level of the store).
  @discardableResult
  public static func create(
    named name: String,
    in parentID: Folder.ID?,
    id: UUID = UUID(),
    db: Database
  ) throws -> Folder {
    let folder = Folder(id: id, parentID: parentID, name: name)
    try Folder.insert { folder }.execute(db)
    return folder
  }

  public static func rename(_ id: Folder.ID, to name: String, db: Database) throws {
    try Folder.find(id).update { $0.name = name }.execute(db)
  }

  /// Moves a folder under another folder in the same store (`nil` = top level).
  /// Throws `BreveError.folderMoveWouldCreateCycle` if `parentID` is the folder or a descendant.
  public static func move(_ id: Folder.ID, to parentID: Folder.ID?, db: Database) throws {
    if let parentID {
      let folders = try Folder.all.fetchAll(db)
      if parentID == id || descendantIDs(of: id, in: folders).contains(parentID) {
        throw BreveError.folderMoveWouldCreateCycle
      }
    }
    try Folder.find(id).update { $0.parentID = parentID }.execute(db)
  }

  /// Trashes every note in the folder and its subfolders (moving them to the top level), and
  /// marks the folders for deletion, which hides them. `purgePendingDeletions` deletes them
  /// later: in iCloud, only once the notes' changes have been sent, or iCloud refuses.
  public static func trash(_ id: Folder.ID, now: Date = Date(), db: Database) throws {
    let folders = try Folder.all.fetchAll(db)
    let folderIDs = descendantIDs(of: id, in: folders).union([id])
    let affected = folderIDs.map(Optional.some)
    // Notes already in the trash keep their date.
    try Note
      .where { $0.folderID.in(affected) && $0.trashedAt.is(nil) }
      .update { $0.trashedAt = #bind(now) }
      .execute(db)
    try Note
      .where { $0.folderID.in(affected) }
      .update {
        $0.isTrashed = true
        $0.folderID = #bind(nil)
        $0.modifiedAt = now
      }
      .execute(db)
    try markForDeletion(folderIDs, db: db)
  }

  /// Hides folders until `purgePendingDeletions` deletes them.
  static func markForDeletion(_ ids: some Collection<Folder.ID>, db: Database) throws {
    guard !ids.isEmpty else { return }
    try Folder.unscoped
      .where { $0.id.in(ids) }
      .update { $0.isPendingDeletion = true }
      .execute(db)
  }

  /// What `purgePendingDeletions` did.
  public struct PurgeResult: Equatable, Sendable {
    /// Folders deleted.
    public var deleted = 0
    /// Folders kept for now because notes still referred to them; those notes were moved to
    /// the top level, and the folders go on a later pass.
    public var waiting = 0
  }

  /// Deletes folders marked for deletion that nothing refers to.
  ///
  /// Anything still in such a folder arrived after it was deleted (from another Mac), so it's
  /// kept: notes and visible subfolders move to the top level, and the folder is deleted on a
  /// later pass, after those changes have been sent. Safe to call at any time.
  @discardableResult
  public static func purgePendingDeletions(now: Date = Date(), db: Database) throws -> PurgeResult {
    let pending = try Folder.unscoped.where(\.isPendingDeletion).select(\.id).fetchAll(db)
    guard !pending.isEmpty else { return PurgeResult() }
    let pendingIDs = pending.map(Optional.some)

    try Folder
      .where { $0.parentID.in(pendingIDs) }
      .update { $0.parentID = #bind(nil) }
      .execute(db)
    let referenced = Set(
      try Note.where { $0.folderID.in(pendingIDs) }.select(\.folderID).fetchAll(db).compactMap { $0 }
    )
    if !referenced.isEmpty {
      try Note
        .where { $0.folderID.in(pendingIDs) }
        .update {
          $0.folderID = #bind(nil)
          $0.modifiedAt = now
        }
        .execute(db)
    }
    let deletable = pending.filter { !referenced.contains($0) }
    try Folder.unscoped.where { $0.id.in(deletable) }.delete().execute(db)
    return PurgeResult(deleted: deletable.count, waiting: referenced.count)
  }

  /// IDs of every folder below `id` (not including `id` itself).
  static func descendantIDs(of id: Folder.ID, in folders: [Folder]) -> Set<Folder.ID> {
    let childrenByParent = Dictionary(grouping: folders, by: \.parentID)
    var result: Set<Folder.ID> = []
    var pending = [id]
    while let next = pending.popLast() {
      for child in childrenByParent[next] ?? [] where result.insert(child.id).inserted {
        pending.append(child.id)
      }
    }
    return result
  }
}

extension NoteRevision {
  /// Saves a revision of the note's current body, unless it matches the latest revision.
  ///
  /// The app calls this at the end of an editing session (idle, switching notes, closing),
  /// not on every keystroke.
  ///
  /// - Returns: `true` if a revision was inserted.
  @discardableResult
  public static func recordIfChanged(
    noteID: Note.ID,
    deviceName: String,
    id: UUID = UUID(),
    now: Date = Date(),
    db: Database
  ) throws -> Bool {
    guard let body = try Note.find(noteID).select(\.body).fetchOne(db) else { return false }
    let latest = try NoteRevision
      .where { $0.noteID.eq(noteID) }
      .order { $0.createdAt.desc() }
      .limit(1)
      .select(\.body)
      .fetchOne(db)
    guard latest != body else { return false }
    try NoteRevision.insert {
      NoteRevision(id: id, noteID: noteID, body: body, createdAt: now, deviceName: deviceName)
    }
    .execute(db)
    return true
  }
}
