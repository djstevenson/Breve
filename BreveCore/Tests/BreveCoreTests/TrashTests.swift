import Foundation
import Testing

@testable import BreveCore

@Suite struct TrashTests {
  let start = Date(timeIntervalSince1970: 1_800_000_000)
  let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
  }()

  @Test func trashingRecordsWhen() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# Gone", now: start, db: db)
      try Note.trash(note.id, now: start.addingTimeInterval(60), db: db)
      // Trashing again keeps the first date.
      try Note.trash(note.id, now: start.addingTimeInterval(120), db: db)
      let trashed = try #require(try Note.find(note.id).fetchOne(db))
      #expect(trashed.isTrashed)
      #expect(trashed.trashedAt == start.addingTimeInterval(60))
    }
  }

  @Test func trashingAFolderRecordsWhenButKeepsEarlierDates() throws {
    let database = try makeDatabase()
    try database.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      let earlier = try Note.create(in: folder.id, body: "# Earlier", db: db)
      let other = try Note.create(in: folder.id, body: "# Other", db: db)
      try Note.trash(earlier.id, now: start, db: db)
      try Folder.trash(folder.id, now: start.addingTimeInterval(60), db: db)
      #expect(try Note.find(earlier.id).fetchOne(db)?.trashedAt == start)
      #expect(try Note.find(other.id).fetchOne(db)?.trashedAt == start.addingTimeInterval(60))
    }
  }

  @Test func putBackReturnsToTheFolder() throws {
    let database = try makeDatabase()
    try database.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "# Back", db: db)
      try Note.trash(note.id, db: db)
      try Note.putBack(note.id, db: db)
      let back = try #require(try Note.find(note.id).fetchOne(db))
      #expect(!back.isTrashed && back.trashedAt == nil && back.folderID == folder.id)
    }
  }

  @Test func putBackGoesToTheTopLevelWhenTheFolderIsGone() throws {
    let database = try makeDatabase()
    try database.write { db in
      let pending = try Folder.create(named: "Pending", in: nil, db: db)
      let gone = try Folder.create(named: "Gone", in: nil, db: db)
      let first = try Note.create(in: pending.id, body: "# One", db: db)
      let second = try Note.create(in: gone.id, body: "# Two", db: db)
      try Note.trash(first.id, db: db)
      try Note.trash(second.id, db: db)
      try Folder.markForDeletion([pending.id], db: db)
      try Folder.find(gone.id).delete().execute(db)

      try Note.putBack(first.id, db: db)
      try Note.putBack(second.id, db: db)
      #expect(try Note.find(first.id).fetchOne(db)?.folderID == nil)
      #expect(try Note.find(second.id).fetchOne(db)?.folderID == nil)
      #expect(try Note.where(\.isTrashed).fetchCount(db) == 0)
    }
  }

  @Test func deleteFromTrashOnlyDeletesTrashedNotes() throws {
    let database = try makeDatabase()
    try database.write { db in
      let kept = try Note.create(in: nil, body: "# Kept", db: db)
      let trashed = try Note.create(in: nil, body: "# Trashed", db: db)
      try NoteRevision.recordIfChanged(noteID: trashed.id, deviceName: "A", db: db)
      try Note.trash(trashed.id, db: db)

      #expect(try Note.deleteFromTrash([kept.id, trashed.id], db: db) == 1)
      #expect(try Note.all.fetchAll(db).map(\.id) == [kept.id])
      #expect(try NoteRevision.where { $0.noteID.eq(trashed.id) }.fetchCount(db) == 0)
    }
  }

  @Test func emptyTrashDeletesEveryTrashedNote() throws {
    let database = try makeDatabase()
    try database.write { db in
      let kept = try Note.create(in: nil, body: "# Kept", db: db)
      for title in ["A", "B"] {
        try Note.trash(try Note.create(in: nil, body: "# \(title)", db: db).id, db: db)
      }
      #expect(try Note.emptyTrash(db: db) == 2)
      #expect(try Note.all.fetchAll(db).map(\.id) == [kept.id])
    }
  }

  @Test func expiredNotesAreDeletedAfter30Days() throws {
    let database = try makeDatabase()
    try database.write { db in
      let old = try Note.create(in: nil, body: "# Old", db: db)
      let recent = try Note.create(in: nil, body: "# Recent", db: db)
      try Note.trash(old.id, now: start, db: db)
      try Note.trash(recent.id, now: start.addingTimeInterval(86_400), db: db)
      // Trashed by an older Breve: no date, so it counts from its last change.
      let undated = try Note.create(in: nil, body: "# Undated", now: start, db: db)
      try Note.find(undated.id).update { $0.isTrashed = true }.execute(db)

      let justBefore = calendar.date(byAdding: .day, value: 30, to: start)!.addingTimeInterval(-1)
      #expect(try Note.purgeExpiredTrash(now: justBefore, calendar: calendar, db: db) == 0)
      let due = calendar.date(byAdding: .day, value: 30, to: start)!
      #expect(try Note.purgeExpiredTrash(now: due, calendar: calendar, db: db) == 2)
      #expect(try Note.all.fetchAll(db).map(\.id) == [recent.id])
    }
  }

  @Test func daysLeftRoundsUp() {
    let days = { (offset: TimeInterval) in
      Note.daysLeftInTrash(trashedAt: start, now: start.addingTimeInterval(offset), calendar: calendar)
    }
    #expect(days(0) == 30)
    #expect(days(1) == 30)
    #expect(days(29 * 86_400 + 1) == 1)
    #expect(days(30 * 86_400) == 0)
    #expect(days(40 * 86_400) == 0)
  }

  @Test func trashedNotesListNewestFirst() throws {
    let database = try makeDatabase()
    try database.write { db in
      _ = try Note.create(in: nil, body: "# Not trashed", db: db)
      let first = try Note.create(in: nil, body: "# First", db: db)
      let second = try Note.create(in: nil, body: "# Second", db: db)
      try Note.trash(first.id, now: start, db: db)
      try Note.trash(second.id, now: start.addingTimeInterval(60), db: db)
      let trashed = try TrashedNote.all.fetchAll(db)
      #expect(trashed.map(\.title) == ["Second", "First"])
      #expect(trashed.map(\.trashedAt) == [start.addingTimeInterval(60), start])
    }
  }

  @Test func migrationDatesNotesAlreadyInTheTrash() throws {
    let database = try DatabaseQueue()
    try DatabaseMigrator.breve.migrate(database, upTo: "Folders pending deletion")
    let id = try database.write { db in
      let id = try insertOldNote(in: nil, body: "# Old", db: db)
      try #sql(#"UPDATE "notes" SET "isTrashed" = 1"#).execute(db)
      return id
    }
    try DatabaseMigrator.breve.migrate(database)
    let note = try #require(try database.read { db in try Note.find(id).fetchOne(db) })
    #expect(note.trashedAt == note.modifiedAt)
  }
}
