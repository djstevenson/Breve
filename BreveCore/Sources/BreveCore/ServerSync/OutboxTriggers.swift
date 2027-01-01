import BreveSyncAPI
import Foundation
import SQLiteData

/// Temporary triggers that queue every change to a synced table in `syncOutbox`.
///
/// Installed only while syncing with our own server (by `ServerSyncEngine`), on the writer
/// connection, like the search triggers. Deletes cascade (a note takes its revisions, tags and
/// attachments with it), and SQLite fires triggers for those too, so the children's
/// deletions are queued as well.
///
/// While the engine writes what it pulled it puts a row in `temp.syncApplying`, and the
/// triggers do nothing: changes from the server mustn't be sent back.
enum OutboxTriggers {
  /// The synced tables and the kind of record each holds, parents first.
  static let tables: [(table: String, kind: SyncRecord.Kind)] = [
    ("folders", .folder), ("tags", .tag), ("notes", .note),
    ("noteTags", .noteTag), ("noteRevisions", .revision), ("attachments", .attachment),
  ]

  static func table(for kind: SyncRecord.Kind) -> String {
    tables.first { $0.kind == kind }!.table
  }

  static func install(_ db: Database) throws {
    try createApplyingTable(db)
    for (table, kind) in tables {
      for (event, row) in [("INSERT", "new"), ("UPDATE", "new"), ("DELETE", "old")] {
        try db.execute(sql: """
          CREATE TEMP TRIGGER IF NOT EXISTS "breve_outbox_\(table)_\(event.lowercased())"
          AFTER \(event) ON "\(table)"
          WHEN NOT EXISTS (SELECT 1 FROM temp."syncApplying")
          BEGIN
            INSERT INTO "syncOutbox" ("id", "kind", "changedAt")
              VALUES (\(row)."id", '\(kind.rawValue)', CAST(unixepoch('subsec') * 1000 AS INTEGER))
              ON CONFLICT ("id") DO UPDATE SET
                "changedAt" = excluded."changedAt", "version" = "version" + 1, "rejection" = NULL;
          END
          """)
      }
    }
  }

  /// Runs `body` with the triggers switched off (see the type's description).
  static func applying<T>(_ db: Database, _ body: () throws -> T) throws -> T {
    try createApplyingTable(db)
    try db.execute(sql: #"INSERT INTO temp."syncApplying" VALUES (1)"#)
    defer { _ = try? db.execute(sql: #"DELETE FROM temp."syncApplying""#) }
    return try body()
  }

  private static func createApplyingTable(_ db: Database) throws {
    try db.execute(sql: #"CREATE TEMP TABLE IF NOT EXISTS "syncApplying" ("on" INTEGER)"#)
  }
}
