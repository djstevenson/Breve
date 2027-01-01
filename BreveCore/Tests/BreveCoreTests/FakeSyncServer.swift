import BreveSyncAPI
import Foundation

@testable import BreveCore

/// An in-memory sync server with the same rules as BreveServer's `RecordStore`: one global
/// seq, newest `changedAt` wins, and a note's losing text is kept as a "(conflict)" revision.
actor FakeSyncServer {
  /// This server's identity (`InfoResponse.serverID`).
  nonisolated let id = UUID()
  private(set) var records: [UUID: SyncRecord] = [:]
  private var writers: [UUID: String] = [:]
  private(set) var seq: Int64 = 0
  private(set) var blobs: [String: Data] = [:]
  var purgedThroughSeq: Int64 = 0
  /// Every pushed record, in the order received.
  private(set) var pushLog: [SyncRecord] = []

  /// A device's connection to this server.
  nonisolated func device(_ name: String) -> FakeDevice { FakeDevice(server: self, name: name) }

  func pull(after: Int64, limit: Int) throws -> ChangesResponse {
    if after < purgedThroughSeq { throw SyncTransportError.gone }
    let newer = records.values.filter { $0.seq! > after }.sorted { $0.seq! < $1.seq! }
    let page = Array(newer.prefix(limit))
    return ChangesResponse(records: page, next: page.last?.seq ?? after, hasMore: newer.count > limit)
  }

  /// Every live record, parents first, then by ID. The page token is the index to resume at.
  func snapshot(page: String?, limit: Int) throws -> SnapshotResponse {
    let order = Dictionary(uniqueKeysWithValues: SyncRecord.Kind.allCases.enumerated().map { ($1, $0) })
    let live = records.values.filter { !$0.deleted }
      .sorted { (order[$0.kind]!, $0.id.uuidString) < (order[$1.kind]!, $1.id.uuidString) }
    let start = page.flatMap(Int.init) ?? 0
    let end = min(start + limit, live.count)
    return SnapshotResponse(records: Array(live[start..<end]), nextPage: end < live.count ? String(end) : nil, resumeSeq: seq)
  }

  func push(_ changes: [PushChange], from device: String) -> PushResponse {
    PushResponse(results: changes.map { apply($0, from: device) })
  }

  private func apply(_ change: PushChange, from device: String) -> PushResult {
    let incoming = change.record
    pushLog.append(incoming)
    do { try incoming.validateForPush() } catch { return .rejected(id: incoming.id, reason: .invalid(error.description)) }
    if let sha = incoming.payload?.attachmentBlob, blobs[sha] == nil {
      return .rejected(id: incoming.id, reason: .missingBlob(sha256: sha))
    }
    if let stored = records[incoming.id] {
      if Conflict.isSame(incoming, stored) { return .applied(id: incoming.id, seq: stored.seq!) }
      if change.baseSeq != stored.seq {
        switch Conflict.winner(incoming: incoming, stored: stored) {
        case .stored:
          keepLosingText(of: incoming, against: stored, deviceName: device)
          return .superseded(record: stored)
        case .incoming:
          keepLosingText(of: stored, against: incoming, deviceName: writers[stored.id] ?? "?")
        }
      }
    }
    return .applied(id: incoming.id, seq: write(incoming, by: device))
  }

  @discardableResult
  private func write(_ record: SyncRecord, by device: String) -> Int64 {
    seq += 1
    var record = record
    record.seq = seq
    records[record.id] = record
    writers[record.id] = device
    return seq
  }

  private func keepLosingText(of loser: SyncRecord, against winner: SyncRecord, deviceName: String) {
    guard case .note(let losing) = loser.payload, !losing.body.isEmpty else { return }
    if case .note(let winning) = winner.payload, winning.body == losing.body { return }
    let now = SyncAPI.normalized(Date())
    write(SyncRecord(id: UUID(), changedAt: now, payload: .revision(.init(
      noteID: loser.id, body: losing.body, createdAt: now, deviceName: "\(deviceName) (conflict)"
    ))), by: deviceName)
  }

  /// Stores a record as if another device had pushed it.
  @discardableResult
  func store(_ record: SyncRecord, by device: String = "Elsewhere") -> Int64 { write(record, by: device) }

  func putBlob(_ data: Data, sha256: String) { blobs[sha256] = data }

  func setPurgedThroughSeq(_ seq: Int64) { purgedThroughSeq = seq }

  /// Forgets a tombstone, as `purge-tombstones` does after 180 days.
  func purge(_ id: UUID) {
    guard let record = records[id], record.deleted else { return }
    records[id] = nil
    purgedThroughSeq = max(purgedThroughSeq, record.seq!)
  }
}

struct FakeDevice: SyncTransport {
  let server: FakeSyncServer
  let name: String

  func info() async throws -> InfoResponse {
    InfoResponse(serverVersion: "fake", serverID: server.id, latestSeq: await server.seq, deviceID: UUID(), deviceName: name)
  }

  func pull(after: Int64, limit: Int) async throws -> ChangesResponse { try await server.pull(after: after, limit: limit) }
  func snapshot(page: String?, limit: Int) async throws -> SnapshotResponse { try await server.snapshot(page: page, limit: limit) }
  func push(_ changes: [PushChange]) async throws -> PushResponse { await server.push(changes, from: name) }
  func hasBlob(_ sha256: String) async throws -> Bool { await server.blobs[sha256] != nil }
  func putBlob(_ data: Data, sha256: String) async throws { await server.putBlob(data, sha256: sha256) }

  func blob(_ sha256: String) async throws -> Data {
    guard let data = await server.blobs[sha256] else { throw SyncTransportError.notFound }
    return data
  }
}
