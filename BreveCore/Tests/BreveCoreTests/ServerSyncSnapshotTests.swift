import BreveSyncAPI
import Foundation
import SQLiteData
import Testing

@testable import BreveCore

@Suite struct FirstSyncTests {
  @Test func anEmptyServerGetsEverything() async throws {
    let server = FakeSyncServer()
    // Notes written before server sync was switched on, so the outbox never saw them.
    let database = try openBreveDatabase(at: nil)
    try await database.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "# Tea", db: db)
      try Note.addTag(named: "drinks", to: note.id, db: db)
    }
    let engine = try ServerSyncEngine(database: database, transport: server.device("A"), deviceName: "A")
    #expect(try await engine.sync().pushed == 4)
    #expect(await server.records.count == 4)
    #expect(try await database.read { db in try OutboxEntry.all.fetchCount(db) } == 0)
  }

  @Test func theServerWinsAndDifferentTextIsKept() async throws {
    let server = FakeSyncServer()
    let now = SyncAPI.normalized(Date())
    let (differs, same) = (UUID(), UUID())
    for (id, body) in [(differs, "# Server text"), (same, "# Same")] {
      await server.store(SyncRecord(id: id, changedAt: now, payload: .note(.init(folderID: nil, body: body, createdAt: now, modifiedAt: now))))
    }
    let database = try openBreveDatabase(at: nil)
    let onlyHere = try await database.write { db in
      try Note.create(in: nil, body: "# Mac text", id: differs, now: now, db: db)
      try Note.create(in: nil, body: "# Same", id: same, now: now, db: db)
      return try Note.create(in: nil, body: "# Only here", now: now, db: db).id
    }
    let engine = try ServerSyncEngine(database: database, transport: server.device("A"), deviceName: "A")
    try await engine.sync()

    let notes = try await database.read { db in try Note.all.fetchAll(db) }
    #expect(notes.first { $0.id == differs }?.body == "# Server text")
    let revisions = try await database.read { db in try NoteRevision.all.fetchAll(db) }
    #expect(revisions.map(\.body) == ["# Mac text"] && revisions.map(\.noteID) == [differs])
    #expect(revisions.map(\.deviceName) == ["A (conflict)"])
    // The kept text and the Mac-only note went to the server.
    let onServer = await server.records
    #expect(onServer[onlyHere] != nil)
    #expect(onServer[revisions[0].id] != nil)
    #expect(onServer.count == 4)
  }

  @Test func aMacThatWasAwayTooLongStartsAgain() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let b = try TestMac("B", server: server)
    let (gone, kept) = try await a.write { db in
      (try Note.create(in: nil, body: "# Gone", db: db).id, try Note.create(in: nil, body: "# Kept", db: db).id)
    }
    try await a.sync()
    try await b.sync()

    // B deletes a note; long after, the server purges the tombstone. A, offline all that
    // time, has edited the other note and written a new one.
    try await b.write { db in try Note.find(gone).delete().execute(db) }
    try await b.sync()
    await server.purge(gone)
    try await a.write { db in try Note.updateBody(kept, to: "# Kept, edited", db: db) }
    let new = try await a.write { db in try Note.create(in: nil, body: "# New", db: db).id }

    try await a.sync()
    #expect(try await a.note(gone) == nil)
    #expect(try await a.note(kept)?.body == "# Kept, edited")
    #expect(try await a.outbox().isEmpty)
    try await b.sync()
    #expect(try await b.note(kept)?.body == "# Kept, edited")
    #expect(try await b.note(new)?.body == "# New")
  }
}

/// Answers requests from `handler` instead of the network.
final class StubProtocol: URLProtocol, @unchecked Sendable {
  nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?
  nonisolated(unsafe) static var requests: [URLRequest] = []

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var request = request
    // URLSession moves the body into a stream; read it back for the tests.
    if request.httpBody == nil, let stream = request.httpBodyStream {
      stream.open()
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
      }
      stream.close()
      request.httpBody = data
    }
    Self.requests.append(request)
    let (status, body) = Self.handler?(request) ?? (500, Data())
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

@Suite(.serialized) struct HTTPSyncTransportTests {
  let transport: HTTPSyncTransport = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return HTTPSyncTransport(baseURL: URL(string: "https://sync.example/breve")!, token: "secret", session: URLSession(configuration: configuration))
  }()

  func json(_ value: some Encodable) -> Data { try! SyncAPI.makeEncoder().encode(value) }

  @Test func requestsCarryTheTokenPathAndQuery() async throws {
    StubProtocol.requests = []
    let page = ChangesResponse(records: [], next: 7, hasMore: false)
    StubProtocol.handler = { [page] _ in (200, try! SyncAPI.makeEncoder().encode(page)) }
    #expect(try await transport.pull(after: 7, limit: 50) == page)
    let request = try #require(StubProtocol.requests.last)
    #expect(request.url?.absoluteString == "https://sync.example/breve/v1/changes?after=7&limit=50")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    #expect(request.httpMethod == "GET")
  }

  @Test func pushSendsJSON() async throws {
    StubProtocol.requests = []
    let id = UUID()
    StubProtocol.handler = { _ in (200, try! SyncAPI.makeEncoder().encode(PushResponse(results: [.applied(id: id, seq: 1)]))) }
    let change = PushChange(record: SyncRecord(id: id, changedAt: SyncAPI.normalized(Date()), payload: .tag(.init(name: "x"))), baseSeq: nil)
    #expect(try await transport.push([change]).results == [.applied(id: id, seq: 1)])
    let request = try #require(StubProtocol.requests.last)
    #expect(request.httpMethod == "POST")
    let sent = try SyncAPI.makeDecoder().decode(PushRequest.self, from: try #require(request.httpBody))
    #expect(sent.changes == [change])
  }

  @Test func statusesBecomeErrors() async throws {
    StubProtocol.handler = { _ in (401, Data()) }
    await #expect(throws: SyncTransportError.unauthorized) { try await transport.info() }
    StubProtocol.handler = { _ in (410, Data()) }
    await #expect(throws: SyncTransportError.gone) { try await transport.pull(after: 0, limit: 1) }
    StubProtocol.handler = { _ in (404, Data()) }
    #expect(try await transport.hasBlob(String(repeating: "a", count: 64)) == false)
    StubProtocol.handler = { _ in (413, try! SyncAPI.makeEncoder().encode(ErrorResponse(reason: "Too many."))) }
    await #expect(throws: SyncTransportError.server(status: 413, reason: "Too many.")) { try await transport.push([]) }
  }
}
