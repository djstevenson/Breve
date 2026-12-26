import BreveSyncAPI
import Foundation
import SQLiteData
import Testing

@testable import BreveCore

/// A Mac: its own synced database and engine, talking to a shared fake server.
struct TestMac {
  let database: any DatabaseWriter
  let engine: ServerSyncEngine

  init(_ name: String, server: FakeSyncServer) throws {
    database = try openBreveDatabase(at: nil)
    engine = try ServerSyncEngine(database: database, transport: server.device(name), deviceName: name)
  }

  @discardableResult
  func sync() async throws -> SyncSummary { try await engine.sync() }

  func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
    try await database.write(body)
  }

  func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
    try await database.read(body)
  }

  func outbox() async throws -> [OutboxEntry] {
    try await read { db in try OutboxEntry.all.fetchAll(db) }
  }

  func note(_ id: Note.ID) async throws -> Note? {
    try await read { db in try Note.find(id).fetchOne(db) }
  }
}

/// Lets the clock move on, so edits on different Macs have different `changedAt`s.
func tick() async throws { try await Task.sleep(for: .milliseconds(5)) }

@Suite struct OutboxTests {
  @Test func everyChangeIsQueued() async throws {
    let mac = try TestMac("A", server: FakeSyncServer())
    let (folder, note) = try await mac.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "# Tea", db: db)
      try Note.addTag(named: "drinks", to: note.id, db: db)
      try NoteRevision.insert { NoteRevision(id: UUID(), noteID: note.id, body: "# T", createdAt: Date(), deviceName: "A") }.execute(db)
      return (folder, note)
    }
    var kinds = try await mac.outbox().map(\.kind).sorted()
    #expect(kinds == ["folder", "note", "noteTag", "revision", "tag"])

    // An edit bumps the version; deleting the note queues its children's deletions too.
    let before = try #require(try await mac.outbox().first { $0.id == note.id })
    try await mac.write { db in try Note.updateBody(note.id, to: "# Tea!", db: db) }
    let after = try #require(try await mac.outbox().first { $0.id == note.id })
    #expect(after.version == before.version + 1)

    try await mac.write { db in try OutboxEntry.delete().execute(db) }
    try await mac.write { db in try Note.find(note.id).delete().execute(db) }
    kinds = try await mac.outbox().map(\.kind).sorted()
    #expect(kinds == ["note", "noteTag", "revision"])

    // Nothing is queued while applying changes from the server.
    try await mac.write { db in
      try OutboxEntry.delete().execute(db)
      try OutboxTriggers.applying(db) { try Folder.rename(folder.id, to: "Home", db: db) }
    }
    #expect(try await mac.outbox().isEmpty)
  }

  @Test func recordsRoundTrip() async throws {
    let mac = try TestMac("A", server: FakeSyncServer())
    let copy = try openBreveDatabase(at: nil)
    let now = SyncAPI.normalized(Date())
    let records = try await mac.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "# Tea\nwith milk", now: now, db: db)
      try Note.trash(note.id, now: now, db: db)
      try Note.addTag(named: "drinks", to: note.id, db: db)
      try NoteRevision.insert { NoteRevision(id: UUID(), noteID: note.id, body: "# T", createdAt: now, deviceName: "A") }.execute(db)
      try Attachment.insert {
        Attachment(id: UUID(), noteID: note.id, filename: "a.txt", uti: "public.plain-text", data: Data("hi".utf8), createdAt: now)
      }
      .execute(db)
      return try OutboxEntry.all.fetchAll(db).map {
        try RecordMapping.record(kind: $0.recordKind!, id: $0.id, changedAt: now, db: db)
      }
    }
    #expect(records.count == 6 && records.allSatisfy { !$0.deleted })
    let order = SyncRecord.Kind.allCases
    let copied = try await copy.write { db in
      try OutboxTriggers.applying(db) {
        for record in records.sorted(by: { order.firstIndex(of: $0.kind)! < order.firstIndex(of: $1.kind)! }) {
          try RecordMapping.apply(record, db: db)
        }
      }
      return try records.map { try RecordMapping.record(kind: $0.kind, id: $0.id, changedAt: now, db: db) }
    }
    // Everything but the attachment, whose bytes come separately.
    #expect(copied.filter { $0.kind != .attachment } == records.filter { $0.kind != .attachment })
    #expect(try await copy.read { db in try PendingAttachment.all.fetchCount(db) } == 1)
    #expect(try await copy.read { db in try Note.all.fetchOne(db)?.title } == "Tea")
  }
}

@Suite struct ServerSyncTests {
  @Test func changesTravelBetweenMacs() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let b = try TestMac("B", server: server)
    let (folder, note) = try await a.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "# Tea", db: db)
      try Note.addTag(named: "drinks", to: note.id, db: db)
      return (folder, note)
    }
    let pushed = try await a.sync()
    #expect(pushed.pushed == 4)
    #expect(try await a.outbox().isEmpty)
    // Parents first.
    #expect(await server.pushLog.map(\.kind) == [.folder, .tag, .note, .noteTag])
    // A's own changes coming back aren't applied again.
    #expect(try await a.sync().pulled == 0)

    #expect(try await b.sync().pulled == 4)
    #expect(try await b.note(note.id)?.folderID == folder.id)
    #expect(try await b.read { db in try Note.tagNames(of: note.id, db: db) } == ["drinks"])
    #expect(try await b.outbox().isEmpty)  // Pulled changes aren't queued.

    try await b.write { db in try Note.updateBody(note.id, to: "# Coffee", db: db) }
    try await b.sync()
    try await a.sync()
    #expect(try await a.note(note.id)?.title == "Coffee")

    try await a.write { db in try Note.find(note.id).delete().execute(db) }
    try await a.sync()
    try await b.sync()
    #expect(try await b.note(note.id) == nil)
    #expect(try await b.read { db in try NoteTag.all.fetchCount(db) } == 0)
  }

  @Test func newestEditWinsAndTheOtherIsKept() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let b = try TestMac("B", server: server)
    let note = try await a.write { db in try Note.create(in: nil, body: "# Tea", db: db) }
    try await a.sync()
    try await b.sync()

    // B edits first, A later; B syncs after A, so B's older edit loses.
    try await b.write { db in try Note.updateBody(note.id, to: "# Tea from B", db: db) }
    try await tick()
    try await a.write { db in try Note.updateBody(note.id, to: "# Tea from A", db: db) }
    try await a.sync()
    let summary = try await b.sync()
    #expect(summary.superseded == 1)
    #expect(try await b.note(note.id)?.body == "# Tea from A")
    #expect(try await b.outbox().isEmpty)

    // Both Macs get B's text as a revision.
    try await a.sync()
    for mac in [a, b] {
      let revisions = try await mac.read { db in try NoteRevision.where { $0.noteID.eq(note.id) }.fetchAll(db) }
      #expect(revisions.map(\.body) == ["# Tea from B"])
      #expect(revisions.map(\.deviceName) == ["B (conflict)"])
    }
  }

  @Test func aNewerEditMadeOfflineWins() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let b = try TestMac("B", server: server)
    let note = try await a.write { db in try Note.create(in: nil, body: "# Tea", db: db) }
    try await a.sync()
    try await b.sync()

    try await a.write { db in try Note.updateBody(note.id, to: "# Tea from A", db: db) }
    try await a.sync()
    try await tick()
    // B hasn't pulled A's edit, and edits later: B's edit wins and A's text is kept.
    try await b.write { db in try Note.updateBody(note.id, to: "# Tea from B", db: db) }
    #expect(try await b.sync().superseded == 0)
    try await a.sync()
    #expect(try await a.note(note.id)?.body == "# Tea from B")
    let revisions = try await a.read { db in try NoteRevision.all.fetchAll(db) }
    #expect(revisions.map(\.body) == ["# Tea from A"])
    #expect(revisions.map(\.deviceName) == ["A (conflict)"])
  }

  @Test func pulledRecordsWaitForQueuedChangesAndBrokenReferencesAreRepaired() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let note = try await a.write { db in try Note.create(in: nil, body: "# Mine", db: db) }
    let now = SyncAPI.normalized(Date())
    // Another device changed the note, and pushed records whose parents never arrived.
    await server.store(SyncRecord(id: note.id, changedAt: now - 60, payload: .note(.init(folderID: nil, body: "# Theirs", createdAt: now, modifiedAt: now))))
    let orphanNote = UUID()
    await server.store(SyncRecord(id: orphanNote, changedAt: now, payload: .note(.init(folderID: UUID(), body: "# Lost folder", createdAt: now, modifiedAt: now))))
    await server.store(SyncRecord(id: UUID(), changedAt: now, payload: .revision(.init(noteID: UUID(), body: "x", createdAt: now, deviceName: "C"))))

    try await a.sync()
    // A's change was newer, so it won when pushed; the pulled older version was skipped.
    #expect(try await a.note(note.id)?.body == "# Mine")
    #expect(try await a.note(orphanNote)?.folderID == nil)
    #expect(try await a.read { db in try NoteRevision.all.fetchAll(db).map(\.body) } == ["# Theirs"])
  }

  @Test func refusedChangesWaitUntilChangedAgain() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let folder = try await a.write { db in try Folder.create(named: "Loop", in: nil, db: db) }
    try await a.write { db in try Folder.unscoped.where { $0.id.eq(folder.id) }.update { $0.parentID = #bind(folder.id) }.execute(db) }
    #expect(try await a.sync().rejected == 1)
    #expect(try await a.outbox().first?.rejection?.contains("own parent") == true)
    let pushes = await server.pushLog.count
    try await a.sync()
    #expect(await server.pushLog.count == pushes)  // Not sent again.

    try await a.write { db in try Folder.move(folder.id, to: nil, db: db) }
    #expect(try await a.sync().pushed == 1)
    #expect(try await a.outbox().isEmpty)
  }

  @Test func attachmentsTravelWithTheirBytes() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let b = try TestMac("B", server: server)
    let bytes = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0) })
    let id = UUID()
    try await a.write { db in
      let note = try Note.create(in: nil, body: "![](breve-attachment://\(id))", db: db)
      try Attachment.insert { Attachment(id: id, noteID: note.id, filename: "x.bin", uti: "public.data", data: bytes, createdAt: Date()) }.execute(db)
    }
    try await a.sync()
    #expect(await server.blobs[RecordMapping.sha256(bytes)] == bytes)

    let summary = try await b.sync()
    #expect(summary.downloaded == 1)
    #expect(try await b.read { db in try Attachment.find(id).fetchOne(db)?.data } == bytes)
    #expect(try await b.read { db in try PendingAttachment.all.fetchCount(db) } == 0)
  }
}

/// A transport that runs `beforePush` while a push is on its way.
struct InterruptedDevice: SyncTransport {
  let device: FakeDevice
  let beforePush: @Sendable () async throws -> Void

  func info() async throws -> InfoResponse { try await device.info() }
  func pull(after: Int64, limit: Int) async throws -> ChangesResponse { try await device.pull(after: after, limit: limit) }
  func snapshot(page: String?, limit: Int) async throws -> SnapshotResponse { try await device.snapshot(page: page, limit: limit) }
  func hasBlob(_ sha256: String) async throws -> Bool { try await device.hasBlob(sha256) }
  func putBlob(_ data: Data, sha256: String) async throws { try await device.putBlob(data, sha256: sha256) }
  func blob(_ sha256: String) async throws -> Data { try await device.blob(sha256) }

  func push(_ changes: [PushChange]) async throws -> PushResponse {
    try await beforePush()
    return try await device.push(changes)
  }
}

@Suite struct InterruptedPushTests {
  @Test func anEditMadeDuringAPushStaysQueued() async throws {
    let server = FakeSyncServer()
    let database = try openBreveDatabase(at: nil)
    let id = UUID()
    let transport = InterruptedDevice(device: server.device("A")) {
      try await database.write { db in try Note.updateBody(id, to: "# Second", db: db) }
    }
    let engine = try ServerSyncEngine(database: database, transport: transport, deviceName: "A")
    try await database.write { db in _ = try Note.create(in: nil, body: "# First", id: id, db: db) }
    try await engine.sync()
    // The server got "# First"; "# Second" is still queued for the next push.
    guard case .note(let sent) = await server.records[id]?.payload else {
      Issue.record("The note wasn't pushed")
      return
    }
    #expect(sent.body == "# First")
    #expect(try await database.read { db in try OutboxEntry.all.fetchAll(db).map(\.id) } == [id])
  }
}
