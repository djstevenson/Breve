@testable import App
import BreveSyncAPI
import Fluent
import Foundation
import Testing
import VaporTesting

/// A device talking to the test app over HTTP, the way the Breve app will.
struct TestDevice {
  let app: Application
  let token: String
  let name: String

  init(_ name: String, in app: Application) async throws {
    self.app = app
    self.name = name
    token = try await DeviceAdmin.add(named: name, on: app.db).1
  }

  func push(_ changes: [PushChange]) async throws -> [PushResult] {
    let response = try await app.testing().sendRequest(.POST, "/v1/changes", headers: bearer(token)) { request in
      try request.content.encode(PushRequest(changes: changes))
    }
    #expect(response.status == .ok)
    return try response.content.decode(PushResponse.self).results
  }

  /// Pushes one record and returns its result.
  func push(_ record: SyncRecord, baseSeq: Int64? = nil) async throws -> PushResult {
    try await push([PushChange(record: record, baseSeq: baseSeq)])[0]
  }

  func pull(after: Int64, limit: Int? = nil) async throws -> ChangesResponse {
    var path = "/v1/changes?after=\(after)"
    if let limit { path += "&limit=\(limit)" }
    let response = try await app.testing().sendRequest(.GET, path, headers: bearer(token))
    #expect(response.status == .ok)
    return try response.content.decode(ChangesResponse.self)
  }

  func snapshot(page: String? = nil, limit: Int) async throws -> SnapshotResponse {
    var path = "/v1/snapshot?limit=\(limit)"
    if let page { path += "&page=\(page)" }
    let response = try await app.testing().sendRequest(.GET, path, headers: bearer(token))
    #expect(response.status == .ok)
    return try response.content.decode(SnapshotResponse.self)
  }
}

let t0 = SyncAPI.normalized(Date(timeIntervalSince1970: 1_800_000_000.5))

func folder(_ name: String, id: UUID = UUID(), at time: Date = t0) -> SyncRecord {
  SyncRecord(id: id, changedAt: time, payload: .folder(.init(parentID: nil, name: name)))
}

func note(_ body: String, id: UUID = UUID(), at time: Date = t0, in folderID: UUID? = nil) -> SyncRecord {
  SyncRecord(id: id, changedAt: time, payload: .note(.init(folderID: folderID, body: body, createdAt: t0, modifiedAt: time)))
}

func tag(_ name: String, id: UUID = UUID(), at time: Date = t0) -> SyncRecord {
  SyncRecord(id: id, changedAt: time, payload: .tag(.init(name: name)))
}

/// The seq of an applied result.
func appliedSeq(_ result: PushResult) throws -> Int64 {
  guard case .applied(_, let seq) = result else {
    Issue.record("Expected applied, got \(result)")
    throw CancellationError()
  }
  return seq
}

/// `record` as the server returns it.
func withSeq(_ record: SyncRecord, _ seq: Int64) -> SyncRecord {
  var record = record
  record.seq = seq
  return record
}

extension ServerTests {
  @Suite struct PushPullTests {
    @Test func pushedRecordsPullInSeqOrder() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let work = folder("Work")
        let records = [work, tag("ideas"), note("# Tea", in: work.id)]
        let results = try await mac.push(records.map { PushChange(record: $0, baseSeq: nil) })
        let seqs = try results.map(appliedSeq)
        #expect(seqs == seqs.sorted() && Set(seqs).count == 3)

        let all = try await mac.pull(after: 0)
        #expect(all.records == zip(records, seqs).map { withSeq($0, $1) })
        #expect(all.next == seqs[2])
        #expect(!all.hasMore)

        let first = try await mac.pull(after: 0, limit: 2)
        #expect(first.records.count == 2 && first.hasMore && first.next == seqs[1])
        let rest = try await mac.pull(after: first.next, limit: 2)
        #expect(rest.records.map(\.id) == [records[2].id] && !rest.hasMore)

        let none = try await mac.pull(after: seqs[2])
        #expect(none.records.isEmpty && none.next == seqs[2])
      }
    }

    @Test func tombstonesPullWithoutFields() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let tea = note("# Tea")
        let created = try appliedSeq(try await mac.push(tea))
        let deleted = try appliedSeq(try await mac.push(.tombstone(kind: .note, id: tea.id, changedAt: t0 + 1), baseSeq: created))
        let pulled = try await mac.pull(after: created)
        #expect(pulled.records == [.tombstone(kind: .note, id: tea.id, seq: deleted, changedAt: t0 + 1)])
      }
    }

    @Test func retriedPushIsAppliedOnce() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let tea = note("# Tea")
        let seq = try appliedSeq(try await mac.push(tea))
        // The reply was lost, so the app sends the same change again (still with no baseSeq).
        #expect(try await mac.push(tea) == .applied(id: tea.id, seq: seq))
        #expect(try await mac.pull(after: 0).records.count == 1)
      }
    }

    @Test func invalidRecordsAndMissingBlobsAreRejected() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let withSeq = withSeq(tag("x"), 5)
        guard case .rejected(_, .invalid) = try await mac.push(withSeq) else {
          Issue.record("A pushed seq should be rejected")
          return
        }
        let sha = String(repeating: "ab", count: 32)
        let photo = SyncRecord(id: UUID(), changedAt: t0, payload: .attachment(.init(
          noteID: UUID(), filename: "photo.png", uti: "public.png", createdAt: t0, sha256: sha, size: 3
        )))
        #expect(try await mac.push(photo) == .rejected(id: photo.id, reason: .missingBlob(sha256: sha)))

        // Once the blob is there, the same record goes through.
        let url = app.blobs.url(for: sha)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("png".utf8).write(to: url)
        _ = try appliedSeq(try await mac.push(photo))
      }
    }

    @Test func limitsAndPurgedCursors() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let tooMany = (0...SyncAPI.maximumPushSize).map { PushChange(record: tag("t\($0)"), baseSeq: nil) }
        let response = try await app.testing().sendRequest(.POST, "/v1/changes", headers: bearer(mac.token)) { request in
          try request.content.encode(PushRequest(changes: tooMany))
        }
        #expect(response.status == .payloadTooLarge)

        let state = try #require(try await ServerState.find(1, on: app.db))
        state.purgedThroughSeq = 5
        try await state.save(on: app.db)
        let gone = try await app.testing().sendRequest(.GET, "/v1/changes?after=2", headers: bearer(mac.token))
        #expect(gone.status == .gone)
        _ = try await mac.pull(after: 5)
      }
    }
  }

  @Suite struct ConflictTests {
    @Test func newestWinsAndTheLosingTextIsKept() async throws {
      try await withTestApp { app in
        let a = try await TestDevice("Mac A", in: app)
        let b = try await TestDevice("Mac B", in: app)
        let id = UUID()
        let v1 = try appliedSeq(try await a.push(note("# Tea", id: id, at: t0)))

        // B edits first (newer), based on v1.
        let fromB = note("# Tea from B", id: id, at: t0 + 10)
        let v2 = try appliedSeq(try await b.push(fromB, baseSeq: v1))

        // A edits an older copy, at an earlier time: B's version stays, A's text is kept.
        let olderA = note("# Tea from A", id: id, at: t0 + 5)
        #expect(try await a.push(olderA, baseSeq: v1) == .superseded(record: withSeq(fromB, v2)))
        var revisions = try await conflictRevisions(after: v2, from: a)
        #expect(revisions == [.init(noteID: id, body: "# Tea from A", createdAt: revisions.first?.createdAt ?? t0, deviceName: "Mac A (conflict)")])

        // A tie also keeps the stored version.
        let tie = note("# Tie", id: id, at: t0 + 10)
        guard case .superseded = try await a.push(tie, baseSeq: v1) else {
          Issue.record("A tie should keep the stored record")
          return
        }

        // A edits later than B: A wins, and B's text is kept.
        let laterA = note("# Tea, final", id: id, at: t0 + 20)
        let v3 = try appliedSeq(try await a.push(laterA, baseSeq: v1))
        revisions = try await conflictRevisions(after: v3 - 2, from: a)  // the revision is written just before the note
        #expect(revisions.map(\.body) == ["# Tea from B"])
        #expect(revisions.map(\.deviceName) == ["Mac B (conflict)"])

        let current = try await a.pull(after: 0).records.filter { $0.id == id }
        #expect(current == [withSeq(laterA, v3)])
      }
    }

    @Test func pushesBasedOnTheLatestVersionDontConflict() async throws {
      try await withTestApp { app in
        let a = try await TestDevice("Mac A", in: app)
        let id = UUID()
        let v1 = try appliedSeq(try await a.push(note("# One", id: id, at: t0 + 10)))
        // Even with an older timestamp, an edit of the current version is applied.
        _ = try appliedSeq(try await a.push(note("# Two", id: id, at: t0), baseSeq: v1))
        #expect(try await conflictRevisions(after: 0, from: a).isEmpty)
      }
    }

    /// Revisions created by conflicts, in seq order.
    func conflictRevisions(after seq: Int64, from device: TestDevice) async throws -> [SyncRecord.Revision] {
      try await device.pull(after: seq).records.compactMap {
        if case .revision(let revision) = $0.payload, revision.deviceName.hasSuffix("(conflict)") { revision } else { nil }
      }
    }
  }

  @Suite struct SnapshotTests {
    @Test func snapshotSendsLiveRecordsParentsFirstInPages() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let folders = [folder("A"), folder("B")]
        let notes = [note("# 1"), note("# 2"), note("# 3")]
        let gone = tag("gone")
        // Push children first, to show the snapshot reorders them.
        _ = try await mac.push((notes + folders + [gone]).map { PushChange(record: $0, baseSeq: nil) })
        let goneSeq = try await mac.pull(after: 0).records.first { $0.id == gone.id }?.seq
        let latest = try appliedSeq(try await mac.push(.tombstone(kind: .tag, id: gone.id, changedAt: t0 + 1), baseSeq: goneSeq))

        var pages: [SnapshotResponse] = [try await mac.snapshot(limit: 2)]
        // A change made during the snapshot: it's pulled afterwards from `resumeSeq`.
        let late = folder("Late")
        let lateSeq = try appliedSeq(try await mac.push(late))
        while let next = pages.last?.nextPage {
          pages.append(try await mac.snapshot(page: next, limit: 2))
        }

        #expect(pages.allSatisfy { $0.resumeSeq == latest })
        #expect(pages.dropLast().allSatisfy { $0.records.count == 2 })
        // A snapshot isn't a frozen view: "Late" may or may not be in it, depending on where its
        // random ID sorts. Either way the pull from `resumeSeq` below delivers it.
        let records = pages.flatMap(\.records).filter { $0.id != late.id }
        #expect(!records.contains { $0.id == gone.id })
        #expect(records.map(\.kind) == [.folder, .folder, .note, .note, .note])
        #expect(Set(records.map(\.id)) == Set((folders + notes).map(\.id)))
        let after = try await mac.pull(after: latest)
        #expect(after.records.map(\.id) == [late.id] && after.next == lateSeq)
      }
    }

    @Test func badPageTokensAreRefused() async throws {
      try await withTestApp { app in
        let mac = try await TestDevice("Work Mac", in: app)
        let response = try await app.testing().sendRequest(.GET, "/v1/snapshot?page=nonsense", headers: bearer(mac.token))
        #expect(response.status == .badRequest)
      }
    }
  }

  @Suite struct ConcurrencyTests {
    @Test func concurrentPushesGetDistinctOrderedSeqs() async throws {
      try await withTestApp { app in
        let (a, _) = try await DeviceAdmin.add(named: "Mac A", on: app.db)
        let (b, _) = try await DeviceAdmin.add(named: "Mac B", on: app.db)
        let store = RecordStore(db: app.db, blobs: app.blobs)
        let batchA = (0..<50).map { PushChange(record: tag("a\($0)"), baseSeq: nil) }
        let batchB = (0..<50).map { PushChange(record: tag("b\($0)"), baseSeq: nil) }
        async let pushA = store.push(batchA, from: a)
        async let pushB = store.push(batchB, from: b)
        let seqs = try (await pushA.results + pushB.results).map(appliedSeq)
        #expect(Set(seqs).count == 100)
        let pulled = try await store.pull(after: 0, limit: 1000)
        #expect(pulled.records.map(\.seq) == seqs.sorted().map { Optional($0) })
        // Each push's records are contiguous: one push committed entirely before the other.
        let names = pulled.records.compactMap { if case .tag(let tag) = $0.payload { tag.name.first } else { nil } }
        #expect(names == Array(repeating: names[0], count: 50) + Array(repeating: names[50], count: 50))
      }
    }
  }
}
