import Foundation
import Testing

@testable import BreveSyncAPI

/// A date that survives JSON unchanged.
let when = SyncAPI.normalized(Date(timeIntervalSince1970: 1_800_000_000.123))
let later = when.addingTimeInterval(1)

let noteID = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
let folderID = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
let tagID = UUID(uuidString: "00000000-0000-0000-0000-00000000000C")!
let sha = String(repeating: "ab", count: 32)

/// One live record of each kind.
let samples: [SyncRecord] = [
  SyncRecord(id: folderID, changedAt: when, payload: .folder(.init(parentID: nil, name: "Work"))),
  SyncRecord(id: tagID, changedAt: when, payload: .tag(.init(name: "ideas"))),
  SyncRecord(id: noteID, seq: 7, changedAt: when, payload: .note(.init(
    folderID: folderID, body: "# Tea\n| a | b |", createdAt: when, modifiedAt: later, isTrashed: true, trashedAt: later
  ))),
  SyncRecord(id: UUID(), changedAt: when, payload: .noteTag(.init(noteID: noteID, tagID: tagID))),
  SyncRecord(id: UUID(), changedAt: when, payload: .revision(.init(noteID: noteID, body: "old", createdAt: when, deviceName: "Work Mac"))),
  SyncRecord(id: UUID(), changedAt: when, payload: .attachment(.init(
    noteID: noteID, filename: "photo.png", uti: "public.png", createdAt: when, sha256: sha, size: 1234
  ))),
]

func roundTrip<T: Codable>(_ value: T) throws -> T {
  try SyncAPI.makeDecoder().decode(T.self, from: SyncAPI.makeEncoder().encode(value))
}

func json<T: Encodable>(_ value: T) throws -> String {
  let encoder = SyncAPI.makeEncoder()
  encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  return String(decoding: try encoder.encode(value), as: UTF8.self)
}

@Suite struct RecordCodingTests {
  @Test(arguments: samples)
  func liveRecordsRoundTrip(_ record: SyncRecord) throws {
    #expect(try roundTrip(record) == record)
  }

  @Test(arguments: SyncRecord.Kind.allCases)
  func tombstonesRoundTrip(_ kind: SyncRecord.Kind) throws {
    let tombstone = SyncRecord.tombstone(kind: kind, id: UUID(), seq: 3, changedAt: when)
    let decoded = try roundTrip(tombstone)
    #expect(decoded == tombstone)
    #expect(decoded.deleted)
    #expect(decoded.kind == kind)
  }

  @Test func noteJSONIsStable() throws {
    let record = SyncRecord(id: noteID, changedAt: when, payload: .note(.init(
      folderID: nil, body: "# Tea", createdAt: when, modifiedAt: when
    )))
    #expect(try json(record) == """
      {"changedAt":"2027-01-15T08:00:00.123Z","deleted":false,"id":"00000000-0000-0000-0000-00000000000A",\
      "kind":"note","note":{"body":"# Tea","createdAt":"2027-01-15T08:00:00.123Z","isTrashed":false,\
      "modifiedAt":"2027-01-15T08:00:00.123Z"}}
      """)
  }

  @Test func tombstoneJSONHasNoPayload() throws {
    let tombstone = SyncRecord.tombstone(kind: .folder, id: folderID, seq: 9, changedAt: when)
    #expect(try json(tombstone) == """
      {"changedAt":"2027-01-15T08:00:00.123Z","deleted":true,"id":"00000000-0000-0000-0000-00000000000B",\
      "kind":"folder","seq":9}
      """)
  }

  @Test func rejectsUnknownKindsAndMissingPayloads() {
    let decoder = SyncAPI.makeDecoder()
    let unknown = #"{"id":"00000000-0000-0000-0000-00000000000A","kind":"widget","changedAt":"2027-01-15T08:00:00.123Z","deleted":true}"#
    #expect(throws: DecodingError.self) { try decoder.decode(SyncRecord.self, from: Data(unknown.utf8)) }
    let missing = #"{"id":"00000000-0000-0000-0000-00000000000A","kind":"note","changedAt":"2027-01-15T08:00:00.123Z","deleted":false}"#
    #expect(throws: DecodingError.self) { try decoder.decode(SyncRecord.self, from: Data(missing.utf8)) }
  }
}

@Suite struct DateTests {
  @Test func keepsMilliseconds() throws {
    #expect(try json([when]) == #"["2027-01-15T08:00:00.123Z"]"#)
    #expect(try roundTrip([when]) == [when])
  }

  @Test func normalizingRoundsToTheMillisecond() throws {
    let raw = Date(timeIntervalSince1970: 1_800_000_000.123_456)
    let normal = SyncAPI.normalized(raw)
    #expect(normal != raw)
    #expect(abs(normal.timeIntervalSince(raw)) < 0.001)
    #expect(SyncAPI.normalized(normal) == normal)
    #expect(try roundTrip([normal]) == [normal])
  }

  @Test func formattingIsExactAcrossManyDates() {
    for ms in stride(from: Int64(-86_400_123), through: 1_800_000_000_999, by: 7_777_777_777) {
      let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
      #expect(SyncAPI.parse(SyncAPI.format(date)) == date)
    }
    #expect(SyncAPI.format(Date(timeIntervalSince1970: -0.5)) == "1969-12-31T23:59:59.500Z")
  }

  @Test func acceptsWholeSeconds() throws {
    let date = try SyncAPI.makeDecoder().decode([Date].self, from: Data(#"["2027-01-15T08:00:00Z"]"#.utf8))
    #expect(date == [Date(timeIntervalSince1970: 1_800_000_000)])
  }
}

@Suite struct MessageTests {
  @Test func pushResultsRoundTrip() throws {
    let results: [PushResult] = [
      .applied(id: noteID, seq: 42),
      .superseded(record: samples[2]),
      .rejected(id: noteID, reason: .missingBlob(sha256: sha)),
      .rejected(id: folderID, reason: .invalid("A folder can't be its own parent.")),
    ]
    #expect(try roundTrip(PushResponse(results: results)) == PushResponse(results: results))
    #expect(try json(results[0]) == #"{"id":"00000000-0000-0000-0000-00000000000A","seq":42,"status":"applied"}"#)
    #expect(try json(results[2]) == """
      {"id":"00000000-0000-0000-0000-00000000000A","reason":{"code":"missingBlob","detail":"\(sha)"},"status":"rejected"}
      """)
    #expect(results.map(\.id) == [noteID, noteID, noteID, folderID])
  }

  @Test func otherMessagesRoundTrip() throws {
    let push = PushRequest(changes: samples.map { PushChange(record: $0, baseSeq: $0.seq) })
    #expect(try roundTrip(push) == push)
    let changes = ChangesResponse(records: samples, next: 7, hasMore: true)
    #expect(try roundTrip(changes) == changes)
    let snapshot = SnapshotResponse(records: samples, nextPage: "abc", resumeSeq: 99)
    #expect(try roundTrip(snapshot) == snapshot)
    let info = InfoResponse(serverVersion: "0.1", serverID: UUID(), latestSeq: 99, deviceID: noteID, deviceName: "Work Mac")
    #expect(try roundTrip(info) == info)
  }

  @Test func eventsIgnoreUnknownTypes() throws {
    #expect(try json(ServerEvent.changed(seq: 5)) == #"{"seq":5,"type":"changed"}"#)
    let decoded = try SyncAPI.makeDecoder().decode([ServerEvent].self, from: Data(#"[{"type":"changed","seq":5},{"type":"reset"}]"#.utf8))
    #expect(decoded == [.changed(seq: 5), .unknown(type: "reset")])
  }

  @Test func endpointPaths() {
    #expect(SyncAPI.Endpoint.changes.path == "/v1/changes")
    #expect(SyncAPI.Endpoint.blob(sha256: "ab").components == ["v1", "blobs", "ab"])
  }
}

@Suite struct RuleTests {
  let stored = SyncRecord(id: noteID, seq: 10, changedAt: when, payload: .tag(.init(name: "a")))

  @Test func newestWinsAndTiesKeepTheStoredRecord() {
    var incoming = stored
    incoming.seq = nil
    incoming.changedAt = later
    #expect(Conflict.winner(incoming: incoming, stored: stored) == .incoming)
    incoming.changedAt = when.addingTimeInterval(-1)
    #expect(Conflict.winner(incoming: incoming, stored: stored) == .stored)
    incoming.changedAt = when
    #expect(Conflict.winner(incoming: incoming, stored: stored) == .stored)
  }

  @Test func sameChangeIgnoresSeq() {
    var retried = stored
    retried.seq = nil
    #expect(Conflict.isSame(retried, stored))
    retried.changedAt = later
    #expect(!Conflict.isSame(retried, stored))
  }

  @Test func validation() throws {
    for record in samples where record.seq == nil {
      try record.validateForPush()
    }
    #expect(throws: ValidationError.hasSeq) { try samples[2].validateForPush() }
    let ownParent = SyncRecord(id: folderID, changedAt: when, payload: .folder(.init(parentID: folderID, name: "Loop")))
    #expect(throws: ValidationError.ownParent) { try ownParent.validateForPush() }
    let upper = SyncRecord(id: UUID(), changedAt: when, payload: .attachment(.init(
      noteID: noteID, filename: "a", uti: "public.data", createdAt: when, sha256: sha.uppercased(), size: 1
    )))
    #expect(throws: ValidationError.badSHA256(sha.uppercased())) { try upper.validateForPush() }
    let negative = SyncRecord(id: UUID(), changedAt: when, payload: .attachment(.init(
      noteID: noteID, filename: "a", uti: "public.data", createdAt: when, sha256: sha, size: -1
    )))
    #expect(throws: ValidationError.negativeSize(-1)) { try negative.validateForPush() }
  }

  @Test func kindsArePartsFirstAndReferencesPointUp() {
    #expect(SyncRecord.Kind.allCases == [.folder, .tag, .note, .noteTag, .revision, .attachment])
    #expect(samples.map { $0.payload?.references ?? [] } == [
      [],
      [],
      [.init(kind: .folder, id: folderID)],
      [.init(kind: .note, id: noteID), .init(kind: .tag, id: tagID)],
      [.init(kind: .note, id: noteID)],
      [.init(kind: .note, id: noteID)],
    ])
    #expect(samples.compactMap { $0.payload?.attachmentBlob } == [sha])
  }
}
