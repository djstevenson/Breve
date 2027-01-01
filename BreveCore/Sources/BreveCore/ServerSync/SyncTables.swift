import BreveSyncAPI
import Foundation
import SQLiteData

// The tables that record this Mac's sync with our own server (created by the "Server sync
// state" migration). They never sync themselves.

/// A record changed on this Mac that the server hasn't accepted yet. Written by the outbox
/// triggers (`OutboxTriggers`); the record itself is read from its table when it's pushed.
@Table("syncOutbox")
nonisolated struct OutboxEntry: Hashable, Identifiable, Sendable {
  let id: UUID
  var kind: String
  /// When it last changed, in milliseconds since 1970: the record's `changedAt`.
  var changedAt: Int64
  /// Goes up with every change, so a push only clears the change it actually sent.
  var version: Int64 = 1
  /// Why the server refused it (`rejected(.invalid)`); not pushed again until it changes.
  var rejection: String?

  var recordKind: SyncRecord.Kind? { SyncRecord.Kind(rawValue: kind) }
  var changedDate: Date { SyncAPI.normalized(Date(timeIntervalSince1970: Double(changedAt) / 1000)) }
}

/// The server's seq for a record as this Mac last saw it, sent as `baseSeq` when pushing.
@Table("syncSeqs")
nonisolated struct RecordSeq: Hashable, Identifiable, Sendable {
  let id: UUID
  var seq: Int64
}

/// A pulled attachment record whose bytes haven't been downloaded yet.
@Table("syncPendingAttachments")
nonisolated struct PendingAttachment: Hashable, Identifiable, Sendable {
  let id: UUID
  /// The `SyncRecord`, as JSON.
  var record: String
}

/// The single row of sync state.
@Table("syncState")
nonisolated struct SyncState: Hashable, Identifiable, Sendable {
  let id: Int
  /// The highest seq applied; nil until the first sync has finished.
  var cursor: Int64?
  /// The server that `cursor` and `syncSeqs` belong to (`InfoResponse.serverID`); nil before
  /// the first sync, and for state from before servers had IDs.
  var serverID: UUID?

  // The row always exists (the "Server sync state" migration inserts it).

  static func cursor(_ db: Database) throws -> Int64? {
    try SyncState.find(1).fetchOne(db)?.cursor
  }

  static func setCursor(_ cursor: Int64?, _ db: Database) throws {
    try SyncState.find(1).update { $0.cursor = #bind(cursor) }.execute(db)
  }

  static func serverID(_ db: Database) throws -> UUID? {
    try SyncState.find(1).fetchOne(db)?.serverID
  }

  static func setServerID(_ serverID: UUID?, _ db: Database) throws {
    try SyncState.find(1).update { $0.serverID = #bind(serverID) }.execute(db)
  }
}
