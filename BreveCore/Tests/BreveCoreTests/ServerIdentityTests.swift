import BreveSyncAPI
import Foundation
import SQLiteData
import Testing

@testable import BreveCore

/// A Mac's sync state belongs to one server (`InfoResponse.serverID`). Talking to another, or
/// to the same one set up afresh, starts again with a first-sync merge.
@Suite struct ServerIdentityTests {
  @Test func switchingServersUploadsEverythingToTheNewOne() async throws {
    let database = try openBreveDatabase(at: nil)
    let noteID = try await database.write { db in try Note.create(in: nil, body: "# Tea", db: db).id }
    let old = FakeSyncServer()
    try await ServerSyncEngine(database: database, transport: old.device("A"), deviceName: "A").sync()
    // Pretend the old server had handed out many seqs, so the cursor is far ahead.
    for _ in 0..<5 { try await ServerSyncEngine(database: database, transport: old.device("A"), deviceName: "A").sync() }
    try await database.write { db in try SyncState.setCursor(500, db) }

    let new = FakeSyncServer()
    let summary = try await ServerSyncEngine(database: database, transport: new.device("A"), deviceName: "A").sync()
    #expect(summary.pushed == 1)
    #expect(await new.records[noteID] != nil)
    let state = try await database.read { db in try SyncState.find(1).fetchOne(db) }
    #expect(state?.serverID == new.id)
    #expect(state?.cursor == (await new.seq))
    // The seqs remembered now are the new server's.
    let seq = try await database.read { db in try RecordSeq.find(noteID).fetchOne(db)?.seq }
    #expect(seq == (await new.records[noteID]?.seq))
  }

  @Test func theSameServerCarriesOn() async throws {
    let database = try openBreveDatabase(at: nil)
    try await database.write { db in _ = try Note.create(in: nil, body: "# Tea", db: db) }
    let server = FakeSyncServer()
    try await ServerSyncEngine(database: database, transport: server.device("A"), deviceName: "A").sync()
    let pushes = await server.pushLog.count

    // A new engine (Breve relaunched) talking to the same server: nothing to send again.
    let summary = try await ServerSyncEngine(database: database, transport: server.device("A"), deviceName: "A").sync()
    #expect(summary.pushed == 0 && summary.pulled == 0)
    #expect(await server.pushLog.count == pushes)
    #expect(try await database.read { db in try SyncState.serverID(db) } == server.id)
  }

  @Test func stateFromBeforeServerIDsStartsAgain() async throws {
    // A Mac that synced before servers had IDs: a cursor, seqs, no server ID.
    let database = try openBreveDatabase(at: nil)
    let noteID = try await database.write { db in
      let id = try Note.create(in: nil, body: "# Tea", db: db).id
      try OutboxEntry.delete().execute(db)
      try RecordSeq.insert { RecordSeq(id: id, seq: 42) }.execute(db)
      try SyncState.setCursor(42, db)
      return id
    }
    let server = FakeSyncServer()
    try await ServerSyncEngine(database: database, transport: server.device("A"), deviceName: "A").sync()
    // Without starting again, the note (seq 42 elsewhere, nothing queued) would never be sent.
    #expect(await server.records[noteID] != nil)
    #expect(try await database.read { db in try SyncState.serverID(db) } == server.id)
  }

  @Test func refusedChangesAreSentAgainToANewServer() async throws {
    let database = try openBreveDatabase(at: nil)
    let noteID = try await database.write { db in try Note.create(in: nil, body: "# Tea", db: db).id }
    let old = FakeSyncServer()
    try await ServerSyncEngine(database: database, transport: old.device("A"), deviceName: "A").sync()
    // The old server had refused an edit.
    try await database.write { db in
      try Note.updateBody(noteID, to: "# Tea, refused", db: db)
      try db.execute(sql: #"UPDATE "syncOutbox" SET "rejection" = 'invalid'"#)
    }

    let new = FakeSyncServer()
    try await ServerSyncEngine(database: database, transport: new.device("A"), deviceName: "A").sync()
    guard case .note(let sent) = await new.records[noteID]?.payload else {
      Issue.record("The note wasn't sent to the new server")
      return
    }
    #expect(sent.body == "# Tea, refused")
  }
}
