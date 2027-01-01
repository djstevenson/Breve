import Foundation

// Request and response bodies, one per endpoint (see SYNC-API.md).

/// `GET /v1/info`.
public struct InfoResponse: Codable, Hashable, Sendable {
  public var apiVersion: Int
  public var serverVersion: String
  /// This server's identity: made when its database is created, and kept through backups
  /// and restores. If it isn't the one a Mac last synced with (a different server, or this
  /// one set up afresh), the Mac's cursor and seqs mean nothing here, so it starts again with
  /// a first-sync merge.
  public var serverID: UUID
  /// The highest seq the server has assigned.
  public var latestSeq: Int64
  /// The device the request's token belongs to.
  public var deviceID: UUID
  public var deviceName: String

  public init(apiVersion: Int = SyncAPI.version, serverVersion: String, serverID: UUID, latestSeq: Int64, deviceID: UUID, deviceName: String) {
    self.apiVersion = apiVersion
    self.serverVersion = serverVersion
    self.serverID = serverID
    self.latestSeq = latestSeq
    self.deviceID = deviceID
    self.deviceName = deviceName
  }
}

/// `GET /v1/changes?after=&limit=`: records with `seq > after`, in seq order.
public struct ChangesResponse: Codable, Hashable, Sendable {
  public var records: [SyncRecord]
  /// The cursor to ask for next (the last record's seq, or `after` if there were none).
  public var next: Int64
  /// Whether more records follow; ask again with `after = next`.
  public var hasMore: Bool

  public init(records: [SyncRecord], next: Int64, hasMore: Bool) {
    self.records = records
    self.next = next
    self.hasMore = hasMore
  }
}

/// `GET /v1/snapshot?limit=&page=`: every live record, parents first.
public struct SnapshotResponse: Codable, Hashable, Sendable {
  public var records: [SyncRecord]
  /// The `page` to ask for next; nil on the last page.
  public var nextPage: String?
  /// Once the snapshot is complete, pull `/changes` from here.
  public var resumeSeq: Int64

  public init(records: [SyncRecord], nextPage: String?, resumeSeq: Int64) {
    self.records = records
    self.nextPage = nextPage
    self.resumeSeq = resumeSeq
  }
}

/// `POST /v1/changes`.
public struct PushRequest: Codable, Hashable, Sendable {
  public var changes: [PushChange]

  public init(changes: [PushChange]) {
    self.changes = changes
  }
}

/// One record being pushed.
public struct PushChange: Codable, Hashable, Sendable {
  public var record: SyncRecord
  /// The seq of the server's version this change was based on; nil for a new record.
  public var baseSeq: Int64?

  public init(record: SyncRecord, baseSeq: Int64?) {
    self.record = record
    self.baseSeq = baseSeq
  }
}

/// The reply to a push: one result per change, in the same order.
public struct PushResponse: Codable, Hashable, Sendable {
  public var results: [PushResult]

  public init(results: [PushResult]) {
    self.results = results
  }
}

/// What happened to one pushed record.
public enum PushResult: Hashable, Sendable {
  /// Stored (or already there, for a retried push); `seq` is its seq now.
  case applied(id: UUID, seq: Int64)
  /// Lost to a newer change. Store `record`, the server's version, in place of the local one.
  case superseded(record: SyncRecord)
  /// Not stored. Fix the cause (e.g. upload the blob) and push it again later.
  case rejected(id: UUID, reason: RejectionReason)

  public var id: UUID {
    switch self {
    case .applied(let id, _), .rejected(let id, _): id
    case .superseded(let record): record.id
    }
  }
}

/// Why a pushed record wasn't stored.
public enum RejectionReason: Hashable, Sendable {
  /// The record breaks a rule (see `SyncRecord.validateForPush()`).
  case invalid(String)
  /// An attachment whose blob hasn't been uploaded.
  case missingBlob(sha256: String)
}

/// A message on the `/v1/events` WebSocket.
public enum ServerEvent: Hashable, Sendable {
  /// Changes up to `seq` are ready to pull.
  case changed(seq: Int64)
  /// A type this version doesn't know; ignore it.
  case unknown(type: String)
}

/// The JSON body of an error response: `{ "reason": "…" }`.
public struct ErrorResponse: Codable, Hashable, Sendable {
  public var reason: String

  public init(reason: String) {
    self.reason = reason
  }
}

// MARK: - JSON

// `{"status":"applied","id","seq"}`, `{"status":"superseded","record"}`,
// `{"status":"rejected","id","reason":{"code":"missingBlob","detail":"<sha256>"}}`.
extension PushResult: Codable {
  private enum CodingKeys: String, CodingKey {
    case status, id, seq, record, reason
  }

  private enum Status: String, Codable {
    case applied, superseded, rejected
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(Status.self, forKey: .status) {
    case .applied:
      self = .applied(id: try container.decode(UUID.self, forKey: .id), seq: try container.decode(Int64.self, forKey: .seq))
    case .superseded:
      self = .superseded(record: try container.decode(SyncRecord.self, forKey: .record))
    case .rejected:
      self = .rejected(id: try container.decode(UUID.self, forKey: .id), reason: try container.decode(RejectionReason.self, forKey: .reason))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .applied(let id, let seq):
      try container.encode(Status.applied, forKey: .status)
      try container.encode(id, forKey: .id)
      try container.encode(seq, forKey: .seq)
    case .superseded(let record):
      try container.encode(Status.superseded, forKey: .status)
      try container.encode(record, forKey: .record)
    case .rejected(let id, let reason):
      try container.encode(Status.rejected, forKey: .status)
      try container.encode(id, forKey: .id)
      try container.encode(reason, forKey: .reason)
    }
  }
}

extension RejectionReason: Codable {
  private enum CodingKeys: String, CodingKey {
    case code, detail
  }

  private enum Code: String, Codable {
    case invalid, missingBlob
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let detail = try container.decode(String.self, forKey: .detail)
    switch try container.decode(Code.self, forKey: .code) {
    case .invalid: self = .invalid(detail)
    case .missingBlob: self = .missingBlob(sha256: detail)
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .invalid(let message):
      try container.encode(Code.invalid, forKey: .code)
      try container.encode(message, forKey: .detail)
    case .missingBlob(let sha256):
      try container.encode(Code.missingBlob, forKey: .code)
      try container.encode(sha256, forKey: .detail)
    }
  }
}

// `{"type":"changed","seq":N}`. Unknown types decode as `.unknown`, so a newer server can add
// events without breaking older apps.
extension ServerEvent: Codable {
  private enum CodingKeys: String, CodingKey {
    case type, seq
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let type = try container.decode(String.self, forKey: .type)
    switch type {
    case "changed": self = .changed(seq: try container.decode(Int64.self, forKey: .seq))
    default: self = .unknown(type: type)
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .changed(let seq):
      try container.encode("changed", forKey: .type)
      try container.encode(seq, forKey: .seq)
    case .unknown(let type):
      try container.encode(type, forKey: .type)
    }
  }
}
