import Foundation
import Testing

@testable import BreveCore

@Suite struct SearchIndexTests {
  /// Rows in the two search indexes and the key table.
  func counts(_ db: Database) throws -> [Int] {
    try ["noteTexts", "noteTrigrams", "noteSearchKeys"].map {
      try Int.fetchOne(db, sql: "SELECT count(*) FROM \"\($0)\"") ?? -1
    }
  }

  @Test func indexesFollowEditsAndDeletes() throws {
    let database = try makeDatabase()
    try database.write { db in
      let kept = try Note.create(in: nil, body: "# Pancakes\n\nflour", db: db)
      let gone = try Note.create(in: nil, body: "# Waffles\n\nbatter", db: db)
      try Note.updateBody(kept.id, to: "# Pancakes\n\nbuttermilk", db: db)
      #expect(try Search.plain("buttermilk", store: .iCloud, db: db).map(\.noteID) == [kept.id])
      #expect(try Search.plain("flour", store: .iCloud, db: db).isEmpty)

      try Note.find(gone.id).delete().execute(db)
      #expect(try counts(db) == [1, 1, 1])
      #expect(try Search.plain("batter", store: .iCloud, db: db).isEmpty)
    }
  }

  @Test func migrationKeepsExistingNotesSearchable() throws {
    let database = try DatabaseQueue()
    try DatabaseMigrator.breve.migrate(database, upTo: "Notes remember when they were trashed")
    let id = try database.write { db in
      let id = try insertOldNote(in: nil, body: "# Old\n\nrhubarb crumble", db: db)
      try #sql(#"INSERT INTO "noteTexts" ("noteID", "title", "body") SELECT "id", "title", "body" FROM "notes""#).execute(db)
      try #sql(#"INSERT INTO "noteTrigrams" ("noteID", "body") SELECT "id", "body" FROM "notes""#).execute(db)
      return id
    }
    try DatabaseMigrator.breve.migrate(database)
    try database.write { db in
      try installTriggers(db)
      #expect(try counts(db) == [1, 1, 1])
      #expect(try Search.plain("rhubarb", store: .iCloud, db: db).map(\.noteID) == [id])
      try Note.find(id).delete().execute(db)
      #expect(try counts(db) == [0, 0, 0])
    }
  }

  /// Deleting used to scan both indexes once per note: 3,300 notes took about 7 seconds.
  @Test func deletingManyNotesIsQuick() throws {
    let database = try makeDatabase()
    let body = String(repeating: "Some words of a typical note. ", count: 60)
    try database.write { db in
      for index in 0..<3000 {
        try Note.trash(try Note.create(in: nil, body: "# Note \(index)\n\n" + body, db: db).id, db: db)
      }
    }
    let elapsed = try ContinuousClock().measure {
      _ = try database.write { db in try Note.emptyTrash(db: db) }
    }
    #expect(elapsed < .seconds(1))
    #expect(try database.read { db in try counts(db) } == [0, 0, 0])
  }
}

@Suite struct SyncObservationTests {
  /// Counts the transactions that changed a synced table.
  final class Counter: @unchecked Sendable {
    var value = 0
  }

  @Test func reportsChangesToSyncedTablesOnly() throws {
    let database = try makeDatabase()
    let counter = Counter()
    let observer = BreveSync.observeChanges(in: database) { counter.value += 1 }
    defer { observer.cancel() }

    let note = try database.write { db in try Note.create(in: nil, body: "# One", db: db) }
    _ = try database.write { db in try Folder.create(named: "Work", in: nil, db: db) }
    try database.write { db in try Note.move(note.id, to: nil, db: db) }
    #expect(counter.value == 3)
    // The search indexes aren't synced: changing only them sends nothing.
    try database.write { db in try #sql(#"DELETE FROM "noteTrigrams""#).execute(db) }
    #expect(counter.value == 3)
  }
}
