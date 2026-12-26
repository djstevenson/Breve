import BreveSyncAPI
import CryptoKit
import Foundation
import SQLiteData

/// Converts rows of the synced tables to `SyncRecord`s and back.
enum RecordMapping {
  // MARK: Rows → records

  /// The record to push for `id`: its current row, or a tombstone if it's gone. A folder
  /// waiting to be deleted (`isPendingDeletion`) is pushed as deleted.
  static func record(kind: SyncRecord.Kind, id: UUID, changedAt: Date, db: Database) throws -> SyncRecord {
    let payload = try self.payload(kind: kind, id: id, db: db)
    guard let payload else { return .tombstone(kind: kind, id: id, changedAt: changedAt) }
    return SyncRecord(id: id, changedAt: changedAt, payload: payload)
  }

  private static func payload(kind: SyncRecord.Kind, id: UUID, db: Database) throws -> SyncRecord.Payload? {
    switch kind {
    case .folder:
      guard let folder = try Folder.unscoped.where({ $0.id.eq(id) }).fetchOne(db), !folder.isPendingDeletion else { return nil }
      return .folder(.init(parentID: folder.parentID, name: folder.name))
    case .tag:
      return try Tag.find(id).fetchOne(db).map { .tag(.init(name: $0.name)) }
    case .note:
      return try Note.find(id).fetchOne(db).map { note in
        .note(.init(
          folderID: note.folderID,
          body: note.body,
          createdAt: ms(note.createdAt),
          modifiedAt: ms(note.modifiedAt),
          isTrashed: note.isTrashed,
          trashedAt: note.trashedAt.map(ms)
        ))
      }
    case .noteTag:
      return try NoteTag.find(id).fetchOne(db).map { .noteTag(.init(noteID: $0.noteID, tagID: $0.tagID)) }
    case .revision:
      return try NoteRevision.find(id).fetchOne(db).map {
        .revision(.init(noteID: $0.noteID, body: $0.body, createdAt: ms($0.createdAt), deviceName: $0.deviceName))
      }
    case .attachment:
      return try Attachment.find(id).fetchOne(db).map {
        .attachment(.init(
          noteID: $0.noteID, filename: $0.filename, uti: $0.uti, createdAt: ms($0.createdAt),
          sha256: sha256($0.data), size: Int64($0.data.count)
        ))
      }
    }
  }

  static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func ms(_ date: Date) -> Date { SyncAPI.normalized(date) }

  // MARK: Records → rows

  /// Writes a record from the server into its table: deletes the row for a tombstone,
  /// otherwise inserts or updates it. (Call inside `OutboxTriggers.applying`.)
  ///
  /// A live attachment needs its bytes, which come separately: if this Mac already has the
  /// same bytes, only the details are updated; otherwise the record waits in
  /// `syncPendingAttachments` until the engine has downloaded them.
  static func apply(_ record: SyncRecord, db: Database) throws {
    let id = record.id
    guard let payload = record.payload else {
      switch record.kind {
      case .folder: try Folder.unscoped.where { $0.id.eq(id) }.delete().execute(db)
      case .tag: try Tag.find(id).delete().execute(db)
      case .note: try Note.find(id).delete().execute(db)
      case .noteTag: try NoteTag.find(id).delete().execute(db)
      case .revision: try NoteRevision.find(id).delete().execute(db)
      case .attachment:
        try Attachment.find(id).delete().execute(db)
        try PendingAttachment.find(id).delete().execute(db)
      }
      return
    }
    switch payload {
    case .folder(let folder):
      try Folder.upsert { Folder(id: id, parentID: folder.parentID, name: folder.name) }.execute(db)
    case .tag(let tag):
      try Tag.upsert { Tag(id: id, name: tag.name) }.execute(db)
    case .note(let note):
      try Note.upsert {
        Note(
          id: id, folderID: note.folderID, title: deriveTitle(from: note.body), body: note.body,
          createdAt: note.createdAt, modifiedAt: note.modifiedAt, isTrashed: note.isTrashed, trashedAt: note.trashedAt
        )
      }
      .execute(db)
    case .noteTag(let link):
      try NoteTag.upsert { NoteTag(id: id, noteID: link.noteID, tagID: link.tagID) }.execute(db)
    case .revision(let revision):
      try NoteRevision.upsert {
        NoteRevision(id: id, noteID: revision.noteID, body: revision.body, createdAt: revision.createdAt, deviceName: revision.deviceName)
      }
      .execute(db)
    case .attachment(let attachment):
      if let existing = try Attachment.find(id).fetchOne(db), sha256(existing.data) == attachment.sha256 {
        try insert(attachment, id: id, data: existing.data, db: db)
      } else {
        let json = String(decoding: try SyncAPI.makeEncoder().encode(record), as: UTF8.self)
        try PendingAttachment.upsert { PendingAttachment(id: id, record: json) }.execute(db)
      }
    }
  }

  /// Inserts or updates an attachment row once its bytes are here.
  static func insert(_ attachment: SyncRecord.Attachment, id: UUID, data: Data, db: Database) throws {
    try Attachment.upsert {
      Attachment(id: id, noteID: attachment.noteID, filename: attachment.filename, uti: attachment.uti, data: data, createdAt: attachment.createdAt)
    }
    .execute(db)
  }

  /// After applying a pull: references that still point nowhere (the parent was deleted on
  /// another device, or hasn't been pushed yet) are repaired the way the app already treats
  /// them. A note whose folder is missing (or waiting to be deleted here, so hidden) moves to
  /// the top level; a revision, tag link or
  /// attachment whose note is missing is dropped. (A folder whose parent is missing already
  /// shows at the top level, and `parentID` isn't a foreign key.)
  static func repairReferences(_ db: Database) throws {
    try db.execute(sql: """
      UPDATE "notes" SET "folderID" = NULL
        WHERE "folderID" IS NOT NULL
          AND "folderID" NOT IN (SELECT "id" FROM "folders" WHERE NOT "isPendingDeletion");
      DELETE FROM "noteRevisions" WHERE "noteID" NOT IN (SELECT "id" FROM "notes");
      DELETE FROM "noteTags"
        WHERE "noteID" NOT IN (SELECT "id" FROM "notes") OR "tagID" NOT IN (SELECT "id" FROM "tags");
      DELETE FROM "attachments" WHERE "noteID" NOT IN (SELECT "id" FROM "notes");
      """)
  }
}
