import Foundation
import SQLiteData

// The Trash: each store keeps its trashed notes (`Note.isTrashed`) for 30 days, after which
// they're deleted for good, with their revisions, attachments and tag links.

extension Note {
  /// How long a note stays in the trash.
  public static let trashRetentionDays = 30

  /// When a note trashed at `trashedAt` is deleted for good.
  public static func trashExpiry(trashedAt: Date, calendar: Calendar = .current) -> Date {
    calendar.date(byAdding: .day, value: trashRetentionDays, to: trashedAt) ?? trashedAt
  }

  /// Whole days until a note trashed at `trashedAt` is deleted (rounded up; 0 once due).
  public static func daysLeftInTrash(trashedAt: Date, now: Date = Date(), calendar: Calendar = .current) -> Int {
    let seconds = trashExpiry(trashedAt: trashedAt, calendar: calendar).timeIntervalSince(now)
    return Swift.max(0, Int((seconds / 86_400).rounded(.up)))
  }

  /// Takes a note out of the trash: back into its folder if that's still there, otherwise to
  /// the top level (its folder was deleted with it, or since).
  public static func putBack(_ id: Note.ID, now: Date = Date(), db: Database) throws {
    guard let note = try Note.find(id).fetchOne(db), note.isTrashed else { return }
    var folderID = note.folderID
    // `Folder.find` skips folders waiting to be deleted.
    if let current = folderID, try Folder.find(current).fetchCount(db) == 0 {
      folderID = nil
    }
    try Note
      .find(id)
      .update {
        $0.isTrashed = false
        $0.trashedAt = #bind(nil)
        $0.folderID = #bind(folderID)
        $0.modifiedAt = now
      }
      .execute(db)
  }

  /// Deletes notes for good, if they're in the trash; others are left alone.
  ///
  /// - Returns: How many were deleted.
  @discardableResult
  public static func deleteFromTrash(_ ids: some Collection<Note.ID>, db: Database) throws -> Int {
    let trashed = try Note.where { $0.id.in(ids) && $0.isTrashed }.select(\.id).fetchAll(db)
    try Note.where { $0.id.in(trashed) }.delete().execute(db)
    return trashed.count
  }

  /// Deletes every note in the trash for good.
  @discardableResult
  public static func emptyTrash(db: Database) throws -> Int {
    try deleteFromTrash(try Note.where(\.isTrashed).select(\.id).fetchAll(db), db: db)
  }

  /// Deletes notes that have been in the trash for `trashRetentionDays`. A note trashed by a
  /// version of Breve that didn't record when counts from its last change.
  @discardableResult
  public static func purgeExpiredTrash(now: Date = Date(), calendar: Calendar = .current, db: Database) throws -> Int {
    let cutoff = calendar.date(byAdding: .day, value: -trashRetentionDays, to: now) ?? now
    let expired = try Note
      .where { $0.isTrashed && ($0.trashedAt ?? $0.modifiedAt).lte(cutoff) }
      .select(\.id)
      .fetchAll(db)
    return try deleteFromTrash(expired, db: db)
  }
}

/// A note in the trash, for the sidebar.
@Selection
public nonisolated struct TrashedNote: Hashable, Identifiable, Sendable {
  public let id: Note.ID
  public let title: String
  /// When it was trashed (its last change, if that wasn't recorded).
  public let trashedAt: Date
}

extension TrashedNote {
  /// Notes in the trash, most recently trashed first.
  public static var all: Select<TrashedNote, Note, ()> {
    Note
      .where(\.isTrashed)
      .order { ($0.trashedAt ?? $0.modifiedAt).desc() }
      .select { TrashedNote.Columns(id: $0.id, title: $0.title, trashedAt: $0.trashedAt ?? $0.modifiedAt) }
  }
}
