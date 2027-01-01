import BreveSyncAPI
import Fluent
import Foundation
import SQLKit
import Vapor

/// Pull, push and snapshot over the six record tables (see SYNC-API.md).
struct RecordStore {
  let db: any Database
  let blobs: BlobStore

  private var sql: any SQLDatabase { db as! any SQLDatabase }

  /// The advisory lock key every push takes, so seqs are committed in the order they're
  /// handed out: a reader that has seen seq N can never later find a record below N.
  static let pushLockKey = 0x42_52_45_56  // "BREV"

  // MARK: Pull

  /// Records with `seq > after`, in seq order, at most `limit`.
  func pull(after: Int64, limit: Int) async throws -> ChangesResponse {
    let state = try await ServerState.find(1, on: db)
    if let purged = state?.purgedThroughSeq, after < purged {
      throw Abort(.gone, reason: "Changes before seq \(purged) have been purged; take a fresh snapshot.")
    }
    // Each table's first `limit + 1` rows after the cursor, merged: the overall first
    // `limit` are among them, and the extra row tells us whether there's more.
    var records: [SyncRecord] = []
    for model in recordModels {
      records += try await rows(of: model, after: after, limit: limit + 1)
    }
    records.sort { ($0.seq ?? 0) < ($1.seq ?? 0) }
    let hasMore = records.count > limit
    let page = Array(records.prefix(limit))
    return ChangesResponse(records: page, next: page.last?.seq ?? after, hasMore: hasMore)
  }

  private func rows<M: RecordModel>(of model: M.Type, after: Int64, limit: Int) async throws -> [SyncRecord] {
    try await M.query(on: db)
      .filter(column: "seq", .greaterThan, after)
      .sort("seq")
      .limit(limit)
      .all()
      .map(\.syncRecord)
  }

  // MARK: Snapshot

  /// Where a snapshot has got to, carried between pages as the opaque `page` token.
  struct SnapshotCursor: Codable, Equatable {
    /// The seq to pull from once the snapshot is complete.
    var resumeSeq: Int64
    /// Index into `recordModels` (kind order, parents first).
    var kind: Int
    /// The last ID returned in that kind.
    var afterID: UUID?

    var token: String {
      // swiftlint:disable:next force_try
      let data = try! JSONEncoder().encode(self)
      return data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    }

    init(resumeSeq: Int64, kind: Int = 0, afterID: UUID? = nil) {
      self.resumeSeq = resumeSeq
      self.kind = kind
      self.afterID = afterID
    }

    init(token: String) throws {
      var base64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
      base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
      guard let data = Data(base64Encoded: base64), let cursor = try? JSONDecoder().decode(Self.self, from: data) else {
        throw Abort(.badRequest, reason: "Not a snapshot page token.")
      }
      self = cursor
    }
  }

  /// One page of every live record, parents first, then by ID.
  func snapshot(page token: String?, limit: Int) async throws -> SnapshotResponse {
    var cursor: SnapshotCursor
    if let token {
      cursor = try SnapshotCursor(token: token)
    } else {
      // Read the latest seq while holding the push lock, so no push is half-way through
      // with a seq that isn't committed yet (it would be skipped by the pulls that follow).
      let latest = try await db.transaction { tx in
        let sql = tx as! any SQLDatabase
        try await sql.raw("SELECT pg_advisory_xact_lock(\(literal: Self.pushLockKey))").run()
        return try await ChangeSequence.latest(on: sql)
      }
      cursor = SnapshotCursor(resumeSeq: latest)
    }

    var records: [SyncRecord] = []
    while records.count < limit, cursor.kind < recordModels.count {
      let model: any RecordModel.Type = recordModels[cursor.kind]
      let wanted = limit - records.count
      let page = try await liveRows(of: model, after: cursor.afterID, limit: wanted)
      records += page
      if page.count < wanted {
        // This kind is finished; carry on with the next.
        cursor.kind += 1
        cursor.afterID = nil
      } else {
        cursor.afterID = page.last?.id
      }
    }
    let done = cursor.kind >= recordModels.count
    return SnapshotResponse(records: records, nextPage: done ? nil : cursor.token, resumeSeq: cursor.resumeSeq)
  }

  private func liveRows<M: RecordModel>(of model: M.Type, after: UUID?, limit: Int) async throws -> [SyncRecord] {
    var query = M.query(on: db).filter(column: "deleted", .equal, false)
    if let after { query = query.filter(column: .id, .greaterThan, after) }
    return try await query.sort(.id).limit(limit).all().map(\.syncRecord)
  }

  // MARK: Push

  /// Applies a batch in one transaction and returns a result per change, in order, plus the
  /// latest seq written (nil if nothing was).
  func push(_ changes: [PushChange], from device: Device, now: Date = Date()) async throws -> (results: [PushResult], latestSeq: Int64?) {
    guard changes.count <= SyncAPI.maximumPushSize else {
      throw Abort(.payloadTooLarge, reason: "At most \(SyncAPI.maximumPushSize) records per push.")
    }
    let deviceID = try device.requireID()
    let now = SyncAPI.normalized(now)
    return try await db.transaction { tx in
      try await (tx as! any SQLDatabase).raw("SELECT pg_advisory_xact_lock(\(literal: Self.pushLockKey))").run()
      let writer = PushWriter(db: tx, blobs: blobs, deviceID: deviceID, deviceName: device.name, now: now)
      var results: [PushResult] = []
      for change in changes {
        results.append(try await writer.apply(change, as: recordModel(for: change.record.kind)))
      }
      return (results, writer.latestSeq)
    }
  }
}

/// Applies pushed records inside the push transaction.
private final class PushWriter {
  let db: any Database
  let blobs: BlobStore
  let deviceID: UUID
  let deviceName: String
  let now: Date
  /// The highest seq written by this push.
  private(set) var latestSeq: Int64?

  init(db: any Database, blobs: BlobStore, deviceID: UUID, deviceName: String, now: Date) {
    self.db = db
    self.blobs = blobs
    self.deviceID = deviceID
    self.deviceName = deviceName
    self.now = now
  }

  func apply<M: RecordModel>(_ change: PushChange, as model: M.Type) async throws -> PushResult {
    let incoming = change.record
    do {
      try incoming.validateForPush()
    } catch {
      return .rejected(id: incoming.id, reason: .invalid(error.description))
    }
    if let sha256 = incoming.payload?.attachmentBlob, !blobs.exists(sha256) {
      return .rejected(id: incoming.id, reason: .missingBlob(sha256: sha256))
    }

    guard let row = try await M.find(incoming.id, on: db) else {
      // A new record (or one whose tombstone was purged: either way, store it).
      let row = M()
      try await write(incoming, to: row)
      return .applied(id: incoming.id, seq: row.seq)
    }

    let stored = row.syncRecord
    // The same change again: a push retried after a dropped connection.
    if Conflict.isSame(incoming, stored) {
      return .applied(id: incoming.id, seq: row.seq)
    }
    if change.baseSeq != row.seq {
      // Someone else changed the record since this device last saw it: newest wins, and a
      // note's losing text is kept as a revision.
      switch Conflict.winner(incoming: incoming, stored: stored) {
      case .stored:
        try await keepLosingText(of: incoming, against: stored, deviceName: deviceName)
        return .superseded(record: stored)
      case .incoming:
        let storedBy = try await Device.find(row.deviceID, on: db)?.name ?? "Another device"
        try await keepLosingText(of: stored, against: incoming, deviceName: storedBy)
      }
    }
    try await write(incoming, to: row)
    return .applied(id: incoming.id, seq: row.seq)
  }

  /// Stamps `record` with the next seq and saves it into `row`.
  private func write<M: RecordModel>(_ record: SyncRecord, to row: M) async throws {
    let seq = try await nextSeq()
    row.update(from: record, seq: seq, device: deviceID, now: now)
    try await row.save(on: db)
  }

  /// When a note loses a conflict with different text, saves the losing text as a revision
  /// (which syncs like any other), so it can be recovered.
  private func keepLosingText(of loser: SyncRecord, against winner: SyncRecord, deviceName: String) async throws {
    guard case .note(let losing) = loser.payload, !losing.body.isEmpty else { return }
    if case .note(let winning) = winner.payload, winning.body == losing.body { return }
    let revision = SyncRecord(id: UUID(), changedAt: now, payload: .revision(.init(
      noteID: loser.id,
      body: losing.body,
      createdAt: now,
      deviceName: "\(deviceName) (conflict)"
    )))
    try await write(revision, to: RevisionRow())
  }

  private func nextSeq() async throws -> Int64 {
    struct Row: Decodable { var nextval: Int64 }
    let row = try await (db as! any SQLDatabase).raw("SELECT nextval('change_seq')").first(decoding: Row.self)
    guard let seq = row?.nextval else { throw Abort(.internalServerError, reason: "No seq from change_seq.") }
    latestSeq = seq
    return seq
  }
}
