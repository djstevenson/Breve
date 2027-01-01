import BreveSyncAPI
import Fluent
import Foundation
import SQLKit
import Vapor

/// `breve-server purge-tombstones`: deletes tombstones older than the retention period
/// (`SyncAPI.tombstoneRetentionDays`). Meant to run daily from cron or a systemd timer.
struct PurgeTombstonesCommand: AsyncCommand {
  struct Signature: CommandSignature {}

  var help: String { "Deletes tombstones older than \(SyncAPI.tombstoneRetentionDays) days." }

  func run(using context: CommandContext, signature: Signature) async throws {
    let (count, purgedThrough) = try await TombstonePurge.run(on: context.application.db)
    context.console.print("Purged \(count) tombstones; pulls must now start after seq \(purgedThrough).")
  }
}

enum TombstonePurge {
  /// Deletes tombstones stored before `now` minus the retention period, and raises
  /// `purged_through_seq` to the highest seq deleted: a device whose cursor is below that
  /// could have missed a deletion, so its pulls get 410 and it takes a fresh snapshot.
  /// - Returns: how many were deleted, and the new purge point.
  @discardableResult
  static func run(on db: any Database, now: Date = Date()) async throws -> (count: Int, purgedThroughSeq: Int64) {
    let cutoff = now.addingTimeInterval(-Double(SyncAPI.tombstoneRetentionDays) * 24 * 60 * 60)
    return try await db.transaction { tx in
      let sql = tx as! any SQLDatabase
      // The push lock, so a push can't revive a record while its tombstone is being deleted.
      try await sql.raw("SELECT pg_advisory_xact_lock(\(literal: RecordStore.pushLockKey))").run()
      struct Deleted: Decodable { var seq: Int64 }
      var seqs: [Int64] = []
      for model in recordModels {
        seqs += try await sql.raw("""
          DELETE FROM \(ident: model.schema) WHERE deleted AND stored_at < \(bind: cutoff) RETURNING seq
          """).all(decoding: Deleted.self).map(\.seq)
      }
      guard let state = try await ServerState.find(1, on: tx) else {
        throw Abort(.internalServerError, reason: "No server_state row.")
      }
      if let highest = seqs.max(), highest > state.purgedThroughSeq {
        state.purgedThroughSeq = highest
        try await state.save(on: tx)
      }
      return (seqs.count, state.purgedThroughSeq)
    }
  }
}
