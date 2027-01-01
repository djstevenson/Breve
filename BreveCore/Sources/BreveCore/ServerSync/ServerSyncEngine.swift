import BreveSyncAPI
import Foundation
import SQLiteData

/// What one `sync()` did.
public struct SyncSummary: Hashable, Sendable {
  /// Local changes the server accepted.
  public var pushed = 0
  /// Records from the server written here.
  public var pulled = 0
  /// Local changes that lost to a newer change from another device.
  public var superseded = 0
  /// Local changes the server refused (see `syncOutbox.rejection`).
  public var rejected = 0
  /// Attachments whose bytes were downloaded.
  public var downloaded = 0

  public init() {}

  static func + (a: Self, b: Self) -> Self {
    var sum = a
    sum.pushed += b.pushed
    sum.pulled += b.pulled
    sum.superseded += b.superseded
    sum.rejected += b.rejected
    sum.downloaded += b.downloaded
    return sum
  }
}

/// Keeps synced.sqlite in step with our own sync server (SYNC-API.md).
///
/// Local changes are queued in `syncOutbox` by triggers installed when the engine is created.
/// Each `sync()` pushes them (parents first), then pulls everything newer than the cursor and
/// applies it in one transaction, then downloads the bytes of new attachments.
public actor ServerSyncEngine {
  let database: any DatabaseWriter
  let transport: any SyncTransport
  /// This Mac's name, for revisions that keep text that lost a conflict.
  let deviceName: String

  /// Attachment bytes downloaded at once.
  static let parallelDownloads = 4

  private var running: Task<SyncSummary, any Error>?
  private var rerun = false

  public init(database: any DatabaseWriter, transport: any SyncTransport, deviceName: String) throws {
    self.database = database
    self.transport = transport
    self.deviceName = deviceName
    try database.write { db in try OutboxTriggers.install(db) }
  }

  /// Runs a sync cycle. If one is already running, waits for it and then for one more cycle,
  /// so changes made in the meantime are included.
  @discardableResult
  public func sync() async throws -> SyncSummary {
    if let running {
      rerun = true
      return try await running.value
    }
    let task = Task { try await runCycles() }
    running = task
    return try await task.value
  }

  private func runCycles() async throws -> SyncSummary {
    defer { running = nil }
    var total = SyncSummary()
    repeat {
      rerun = false
      total = total + (try await cycle())
    } while rerun
    return total
  }

  private func cycle() async throws -> SyncSummary {
    try await checkServer()
    var summary = SyncSummary()
    if try await database.read(SyncState.cursor) == nil {
      summary = try await takeSnapshot(isFirstSync: true)
    }
    summary = summary + (try await push())
    do {
      summary = summary + (try await pull())
    } catch SyncTransportError.gone {
      // This Mac was away so long that the server has purged deletions it never saw.
      summary = summary + (try await takeSnapshot(isFirstSync: false))
      summary = summary + (try await push())
    }
    summary = summary + (try await downloadAttachments())
    return summary
  }

  // MARK: Server identity

  /// Makes sure this Mac's sync state belongs to the server it's talking to. Checked every
  /// cycle (one small request), so a server set up afresh while Breve is open is noticed too.
  ///
  /// If this Mac last synced with a different server, or with this one before its database
  /// was made afresh, or before servers had IDs, its cursor and seqs mean nothing here: it
  /// would ask for changes after a seq the server may never have reached, and never upload
  /// what it already has. So, after a backup (`synced-before-server-change`), it forgets them
  /// and this cycle starts with a first-sync merge. Local changes waiting in the outbox stay,
  /// and are sent again even if the old server refused them.
  func checkServer() async throws {
    let serverID = try await transport.info().serverID
    let (known, cursor) = try await database.read { db in (try SyncState.serverID(db), try SyncState.cursor(db)) }
    guard known != serverID else { return }
    if cursor != nil {
      if FileManager.default.fileExists(atPath: database.path) {
        let file = URL(filePath: database.path)
        try Backup.copy(of: database, named: "synced-before-server-change", to: backupDirectory(for: file))
      }
      try await database.write { db in
        try RecordSeq.delete().execute(db)
        try PendingAttachment.delete().execute(db)
        try db.execute(sql: #"UPDATE "syncOutbox" SET "rejection" = NULL"#)
        try SyncState.setCursor(nil, db)
        try SyncState.setServerID(serverID, db)
      }
    } else {
      try await database.write { db in try SyncState.setServerID(serverID, db) }
    }
  }

  // MARK: Snapshot

  /// Fetches every live record and merges it with this Mac's data, then continues from the
  /// snapshot's `resumeSeq`.
  ///
  /// - Records with changes waiting in the outbox are skipped: the push that follows settles
  ///   them, as with a pull.
  /// - Otherwise the server's version is written. On the first sync, a local note whose text
  ///   differs is kept first as a "(conflict)" revision, which is then uploaded too.
  /// - Records only on this Mac are queued for upload if they've never been synced. If they
  ///   have (after a 410), they were deleted elsewhere, so they're deleted here.
  func takeSnapshot(isFirstSync: Bool) async throws -> SyncSummary {
    var records: [SyncRecord] = []
    var page: String?
    var resumeSeq: Int64 = 0
    repeat {
      let response = try await transport.snapshot(page: page, limit: SyncAPI.defaultPageSize)
      records += response.records
      page = response.nextPage
      resumeSeq = response.resumeSeq
    } while page != nil
    let (snapshot, cursor, deviceName) = (records, resumeSeq, deviceName)

    return try await database.write { db in
      try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
      let queued = Set(try OutboxEntry.select(\.id).fetchAll(db))
      let now = SyncAPI.normalized(Date())
      var summary = SyncSummary()
      var keptTexts: [NoteRevision] = []
      try OutboxTriggers.applying(db) {
        for record in snapshot where !queued.contains(record.id) {
          if isFirstSync, case .note(let theirs) = record.payload,
            let mine = try Note.find(record.id).fetchOne(db), !mine.body.isEmpty, mine.body != theirs.body
          {
            keptTexts.append(NoteRevision(id: UUID(), noteID: mine.id, body: mine.body, createdAt: now, deviceName: "\(deviceName) (conflict)"))
          }
          try RecordMapping.apply(record, db: db)
          try self.remember(seq: record.seq, for: record, db: db)
          summary.pulled += 1
        }

        // What this Mac has that the server doesn't.
        let onServer = Set(snapshot.map(\.id))
        let synced = Set(try RecordSeq.select(\.id).fetchAll(db))
        for (table, kind) in OutboxTriggers.tables {
          let ids = try UUID.fetchAll(db, sql: #"SELECT "id" FROM "\#(table)""#)
          for id in ids where !onServer.contains(id) && !queued.contains(id) {
            if synced.contains(id) {
              try RecordMapping.apply(.tombstone(kind: kind, id: id, changedAt: now), db: db)
              try RecordSeq.find(id).delete().execute(db)
            } else {
              try OutboxEntry.insert {
                OutboxEntry(id: id, kind: kind.rawValue, changedAt: Int64((now.timeIntervalSince1970 * 1000).rounded()))
              }
              .execute(db)
            }
          }
        }
        try RecordMapping.repairReferences(db)
        try SyncState.setCursor(cursor, db)
      }
      // Outside `applying`, so the kept texts are queued and uploaded.
      for revision in keptTexts { try NoteRevision.insert { revision }.execute(db) }
      return summary
    }
  }

  /// Local changes waiting to be pushed.
  public func pendingCount() async throws -> Int {
    try await database.read { db in try OutboxEntry.all.fetchCount(db) }
  }

  // MARK: Push

  /// Pushes the outbox, parents first, in batches the server accepts.
  func push() async throws -> SyncSummary {
    let order = Dictionary(uniqueKeysWithValues: SyncRecord.Kind.allCases.enumerated().map { ($1, $0) })
    let entries = try await database.read { db in
      try OutboxEntry.where { $0.rejection.is(nil) }.fetchAll(db)
    }
    .filter { $0.recordKind != nil }
    .sorted { (order[$0.recordKind!]!, $0.changedAt) < (order[$1.recordKind!]!, $1.changedAt) }

    var summary = SyncSummary()
    for start in stride(from: 0, to: entries.count, by: SyncAPI.maximumPushSize) {
      let batch = Array(entries[start..<min(start + SyncAPI.maximumPushSize, entries.count)])
      let changes = try await database.read { db in
        try batch.map { entry in
          PushChange(
            record: try RecordMapping.record(kind: entry.recordKind!, id: entry.id, changedAt: entry.changedDate, db: db),
            baseSeq: try RecordSeq.find(entry.id).fetchOne(db)?.seq
          )
        }
      }
      try await uploadBlobs(for: changes.map(\.record))
      let response = try await transport.push(changes)
      summary = summary + (try await database.write { db in
        try self.applyPushResults(response.results, for: batch, changes: changes, db: db)
      })
    }
    return summary
  }

  /// Uploads the bytes of attachments the server doesn't have yet, one at a time (they can be
  /// up to 50 MB each).
  private func uploadBlobs(for records: [SyncRecord]) async throws {
    for record in records {
      guard case .attachment(let attachment) = record.payload, !(try await transport.hasBlob(attachment.sha256)) else { continue }
      guard let data = try await database.read({ db in try Attachment.find(record.id).fetchOne(db)?.data }) else { continue }
      try await transport.putBlob(data, sha256: attachment.sha256)
    }
  }

  private nonisolated func applyPushResults(
    _ results: [PushResult], for batch: [OutboxEntry], changes: [PushChange], db: Database
  ) throws -> SyncSummary {
    var summary = SyncSummary()
    for (index, result) in results.enumerated() where index < batch.count {
      let entry = batch[index]
      // Was the record changed again while the push was on its way?
      let unchanged = OutboxEntry.where { $0.id.eq(entry.id) && $0.version.eq(entry.version) }
      switch result {
      case .applied(_, let seq):
        try remember(seq: seq, for: changes[index].record, db: db)
        try unchanged.delete().execute(db)
        summary.pushed += 1
      case .superseded(let server):
        // A newer change from another device won. The server kept our text as a revision,
        // which arrives with the pull. If we've changed it again since, that newer change
        // goes in the next push instead.
        guard try unchanged.fetchCount(db) > 0 else { continue }
        try OutboxTriggers.applying(db) { try RecordMapping.apply(server, db: db) }
        try remember(seq: server.seq, for: server, db: db)
        try unchanged.delete().execute(db)
        summary.superseded += 1
      case .rejected(_, .invalid(let reason)):
        try unchanged.update { $0.rejection = #bind(reason) }.execute(db)
        summary.rejected += 1
      case .rejected(_, .missingBlob):
        // The upload must have failed; it's tried again next time.
        summary.rejected += 1
      }
    }
    return summary
  }

  /// Records the seq a record has on the server (forgetting it for a deletion).
  private nonisolated func remember(seq: Int64?, for record: SyncRecord, db: Database) throws {
    if record.deleted || seq == nil {
      try RecordSeq.find(record.id).delete().execute(db)
    } else if let seq {
      try RecordSeq.upsert { RecordSeq(id: record.id, seq: seq) }.execute(db)
    }
  }

  // MARK: Pull

  /// Fetches every change after the cursor and applies them all in one transaction.
  func pull() async throws -> SyncSummary {
    let cursor = try await database.read(SyncState.cursor) ?? 0
    var records: [SyncRecord] = []
    var next = cursor
    var hasMore = true
    while hasMore {
      let page = try await transport.pull(after: next, limit: SyncAPI.defaultPageSize)
      records += page.records
      next = page.next
      hasMore = page.hasMore
    }
    guard next != cursor else { return SyncSummary() }
    let (pulled, finalCursor) = (records, next)
    return try await database.write { db in
      let summary = try self.apply(pulled: pulled, db: db)
      try SyncState.setCursor(finalCursor, db)
      return summary
    }
  }

  /// Writes pulled records, skipping those this Mac has changed since (the outbox wins; the
  /// next push settles it) and those it already has (its own pushes coming back).
  nonisolated func apply(pulled records: [SyncRecord], db: Database) throws -> SyncSummary {
    // A page can mention a note before its folder: check foreign keys at commit, after the
    // repairs below. (Reset automatically when the transaction ends.)
    try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
    let queued = Set(try OutboxEntry.select(\.id).fetchAll(db))
    var summary = SyncSummary()
    try OutboxTriggers.applying(db) {
      for record in records where !queued.contains(record.id) {
        if let seq = record.seq, let known = try RecordSeq.find(record.id).fetchOne(db)?.seq, known >= seq { continue }
        try RecordMapping.apply(record, db: db)
        try remember(seq: record.seq, for: record, db: db)
        summary.pulled += 1
      }
      try RecordMapping.repairReferences(db)
    }
    return summary
  }

  // MARK: Attachments

  /// Downloads the bytes of pulled attachments, a few at a time, and inserts each one when it
  /// arrives. Failures stay pending for the next sync.
  func downloadAttachments() async throws -> SyncSummary {
    let pending = try await database.read { db in try PendingAttachment.all.fetchAll(db) }
    let decoder = SyncAPI.makeDecoder()
    let records = pending.compactMap { try? decoder.decode(SyncRecord.self, from: Data($0.record.utf8)) }
    var summary = SyncSummary()
    let transport = transport
    try await withThrowingTaskGroup(of: (SyncRecord, Data?).self) { group in
      var iterator = records.makeIterator()
      func addNext() {
        guard let record = iterator.next() else { return }
        group.addTask {
          guard case .attachment(let attachment) = record.payload else { return (record, nil) }
          let data = try? await transport.blob(attachment.sha256)
          // Only keep bytes that match the record.
          return (record, data.flatMap { RecordMapping.sha256($0) == attachment.sha256 ? $0 : nil })
        }
      }
      for _ in 0..<Self.parallelDownloads { addNext() }
      while let (record, data) = try await group.next() {
        addNext()
        guard let data, case .attachment(let attachment) = record.payload else { continue }
        let inserted = try await database.write { db in
          // It may have been deleted, or replaced by a newer record, while downloading.
          guard let current = try PendingAttachment.find(record.id).fetchOne(db),
            current.record == pending.first(where: { $0.id == record.id })?.record
          else { return false }
          try PendingAttachment.find(record.id).delete().execute(db)
          guard try Note.find(attachment.noteID).fetchCount(db) > 0 else { return false }
          try OutboxTriggers.applying(db) {
            try RecordMapping.insert(attachment, id: record.id, data: data, db: db)
          }
          return true
        }
        if inserted { summary.downloaded += 1 }
      }
    }
    return summary
  }
}
