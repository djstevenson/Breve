@testable import App
@testable import BreveCore
import BreveSyncAPI
import Foundation
import SQLiteData
import Testing
import VaporTesting

/// A Mac with its own synced database and sync engine.
struct Mac {
  let name: String
  let database: any DatabaseWriter
  let engine: ServerSyncEngine

  @discardableResult
  func sync() async throws -> SyncSummary { try await engine.sync() }

  func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
    try await database.write(body)
  }

  func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
    try await database.read(body)
  }

  func note(_ id: BreveCore.Note.ID) async throws -> BreveCore.Note? {
    try await read { db in try BreveCore.Note.find(id).fetchOne(db) }
  }
}

/// Runs `test` against the real server, listening on a random local port with an empty
/// `breve_test` database. `makeMac` registers a device and gives it a fresh database, with
/// whatever `existing` writes before sync starts (notes it had before switching to the server).
typealias MakeMac = (_ name: String, _ existing: (@Sendable (Database) throws -> Void)?) async throws -> Mac

/// Makes the server's database afresh (as if `/srv/breve/postgres` were wiped and migrated
/// again), keeping the devices so their tokens still work.
typealias ResetServer = () async throws -> Void

func withServer(_ test: (_ makeMac: @escaping MakeMac) async throws -> Void) async throws {
  try await withServer { makeMac, _ in try await test(makeMac) }
}

func withServer(_ test: (_ makeMac: @escaping MakeMac, _ resetServer: @escaping ResetServer) async throws -> Void) async throws {
  try await withApp(configure: { app in
    try await configure(app)
    try await app.autoRevert()
    try await app.autoMigrate()
  }) { app in
    try await app.server.start(address: .hostname("127.0.0.1", port: 0))
    let port = try #require(app.http.server.shared.localAddress?.port)
    let url = try #require(URL(string: "http://127.0.0.1:\(port)"))
    let devices = Devices()
    var result: Result<Void, any Error> = .success(())
    do {
      try await test({ name, existing in
        let (_, token) = try await DeviceAdmin.add(named: name, on: app.db)
        await devices.add(name, token)
        let database = try openBreveDatabase(at: nil)
        if let existing { try await database.write(existing) }
        let transport = HTTPSyncTransport(baseURL: url, token: token, session: URLSession(configuration: .ephemeral))
        return Mac(name: name, database: database, engine: try ServerSyncEngine(database: database, transport: transport, deviceName: name))
      }, {
        try await app.autoRevert()
        try await app.autoMigrate()
        for (name, token) in await devices.all {
          try await App.Device(name: name, tokenHash: DeviceToken.hash(token)).create(on: app.db)
        }
      })
    } catch {
      result = .failure(error)
    }
    await app.server.shutdown()
    try result.get()
  }
}

/// The devices registered so far, with their tokens.
actor Devices {
  private(set) var all: [(String, String)] = []
  func add(_ name: String, _ token: String) { all.append((name, token)) }
}

func tick() async throws { try await Task.sleep(for: .milliseconds(5)) }

// They share breve_test with BreveServer's tests: don't run both at once.
@Suite(.serialized) struct EndToEndTests {
  @Test func changesTravelBetweenMacs() async throws {
    try await withServer { makeMac in
      let a = try await makeMac("Mac A", nil)
      let b = try await makeMac("Mac B", nil)
      let (folder, note) = try await a.write { db in
        let folder = try BreveCore.Folder.create(named: "Work", in: nil, db: db)
        let note = try BreveCore.Note.create(in: folder.id, body: "# Tea", db: db)
        try BreveCore.Note.addTag(named: "drinks", to: note.id, db: db)
        return (folder, note)
      }
      #expect(try await a.sync().pushed == 4)
      #expect(try await b.sync().pulled == 4)
      #expect(try await b.note(note.id)?.folderID == folder.id)
      #expect(try await b.read { db in try BreveCore.Note.tagNames(of: note.id, db: db) } == ["drinks"])

      try await b.write { db in try BreveCore.Note.updateBody(note.id, to: "# Coffee", db: db) }
      try await b.sync()
      try await a.sync()
      #expect(try await a.note(note.id)?.title == "Coffee")

      try await a.write { db in try BreveCore.Note.find(note.id).delete().execute(db) }
      try await a.sync()
      try await b.sync()
      #expect(try await b.note(note.id) == nil)
    }
  }

  @Test func newestWinsAndTheLoserIsKeptOnBothMacs() async throws {
    try await withServer { makeMac in
      let a = try await makeMac("Mac A", nil)
      let b = try await makeMac("Mac B", nil)
      let note = try await a.write { db in try BreveCore.Note.create(in: nil, body: "# Tea", db: db) }
      try await a.sync()
      try await b.sync()

      try await b.write { db in try BreveCore.Note.updateBody(note.id, to: "# Tea from B", db: db) }
      try await tick()
      try await a.write { db in try BreveCore.Note.updateBody(note.id, to: "# Tea from A", db: db) }
      try await a.sync()
      #expect(try await b.sync().superseded == 1)
      try await a.sync()
      for mac in [a, b] {
        #expect(try await mac.note(note.id)?.body == "# Tea from A")
        let revisions = try await mac.read { db in try NoteRevision.all.fetchAll(db) }
        #expect(revisions.map(\.body) == ["# Tea from B"])
        #expect(revisions.map(\.deviceName) == ["Mac B (conflict)"])
      }
    }
  }

  @Test func aNoteAddedToAFolderDeletedElsewhereIsKept() async throws {
    try await withServer { makeMac in
      let a = try await makeMac("Mac A", nil)
      let b = try await makeMac("Mac B", nil)
      let folder = try await a.write { db in try BreveCore.Folder.create(named: "Old", in: nil, db: db) }
      try await a.sync()
      try await b.sync()

      // A deletes the folder while B, not yet knowing, adds a note to it.
      try await a.write { db in try BreveCore.Folder.trash(folder.id, db: db) }
      try await a.sync()
      let note = try await b.write { db in try BreveCore.Note.create(in: folder.id, body: "# Late", db: db) }
      try await b.sync()
      try await a.sync()
      try await a.write { db in _ = try BreveCore.Folder.purgePendingDeletions(db: db) }
      try await a.sync()
      try await b.sync()

      for mac in [a, b] {
        let kept = try #require(try await mac.note(note.id))
        #expect(kept.folderID == nil && !kept.isTrashed)
        #expect(try await mac.read { db in try BreveCore.Folder.all.fetchCount(db) } == 0)
      }
    }
  }

  @Test func attachmentsArriveWithTheSameBytes() async throws {
    try await withServer { makeMac in
      let a = try await makeMac("Mac A", nil)
      let b = try await makeMac("Mac B", nil)
      let bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
      let id = UUID()
      try await a.write { db in
        let note = try BreveCore.Note.create(in: nil, body: "![](breve-attachment://\(id))", db: db)
        try BreveCore.Attachment.insert {
          BreveCore.Attachment(id: id, noteID: note.id, filename: "x.bin", uti: "public.data", data: bytes, createdAt: Date())
        }
        .execute(db)
      }
      try await a.sync()
      #expect(try await b.sync().downloaded == 1)
      #expect(try await b.read { db in try BreveCore.Attachment.find(id).fetchOne(db)?.data } == bytes)
    }
  }

  @Test func aSecondMacJoinsAndMerges() async throws {
    try await withServer { makeMac in
      let a = try await makeMac("Mac A", nil)
      let shared = UUID()
      try await a.write { db in
        _ = try BreveCore.Note.create(in: nil, body: "# Shared, A's text", id: shared, db: db)
        _ = try BreveCore.Note.create(in: nil, body: "# From A", db: db)
      }
      try await a.sync()

      // B already has notes (say, from iCloud), one of them with the same ID.
      let fromB = UUID()
      let b = try await makeMac("Mac B") { db in
        _ = try BreveCore.Note.create(in: nil, body: "# Shared, B's text", id: shared, db: db)
        _ = try BreveCore.Note.create(in: nil, body: "# From B", id: fromB, db: db)
      }
      try await b.sync()
      try await a.sync()

      for mac in [a, b] {
        let bodies = Set(try await mac.read { db in try BreveCore.Note.all.fetchAll(db).map(\.body) })
        #expect(bodies == ["# Shared, A's text", "# From A", "# From B"])
        let revisions = try await mac.read { db in try NoteRevision.all.fetchAll(db) }
        #expect(revisions.map(\.body) == ["# Shared, B's text"])
        #expect(revisions.map(\.deviceName) == ["Mac B (conflict)"])
      }
      #expect(try await a.note(fromB) != nil)
    }
  }

  @Test func aServerMadeAfreshGetsEverythingBack() async throws {
    try await withServer { makeMac, resetServer in
      let a = try await makeMac("Mac A", nil)
      let b = try await makeMac("Mac B", nil)
      let note = try await a.write { db in try BreveCore.Note.create(in: nil, body: "# Tea", db: db) }
      try await a.sync()
      try await b.sync()
      for _ in 0..<3 {
        try await a.write { db in try BreveCore.Note.updateBody(note.id, to: "# Tea \(UUID())", db: db) }
        try await a.sync()
      }
      try await b.sync()

      // The server loses everything; both Macs' cursors are now ahead of it.
      try await resetServer()
      try await b.write { db in try BreveCore.Note.updateBody(note.id, to: "# Tea from B", db: db) }
      try await b.sync()
      try await a.sync()
      #expect(try await a.note(note.id)?.body == "# Tea from B")

      // And new changes still travel both ways.
      let second = try await a.write { db in try BreveCore.Note.create(in: nil, body: "# Coffee", db: db) }
      try await a.sync()
      try await b.sync()
      #expect(try await b.note(second.id)?.body == "# Coffee")
    }
  }
}
