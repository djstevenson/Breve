import CloudKit
import Foundation
import GRDB
import SQLiteData

// iCloud sync of synced.sqlite through SQLiteData's SyncEngine. local.sqlite never syncs, and
// the FTS tables aren't listed, so they stay on each Mac (their triggers keep them current as
// synced changes arrive).

public enum BreveSync {
  /// The CloudKit container (also in Breve.entitlements).
  public static let containerIdentifier = "iCloud.com.ytfc.Breve"

  /// Creates the sync engine for the synced database. Before the very first sync, a copy of
  /// the database is saved to `backupDirectory`.
  static func makeEngine(for database: any DatabaseWriter, backupDirectory: URL) throws -> SyncEngine {
    try backUpBeforeFirstSync(database, to: backupDirectory)
    return try SyncEngine(
      for: database,
      tables: Folder.self, Note.self, NoteRevision.self, Tag.self, NoteTag.self, Attachment.self,
      containerIdentifier: containerIdentifier,
      delegate: AccountChangeBackup(database: database, backupDirectory: backupDirectory)
    )
  }

  /// Saves `synced-before-sync-<timestamp>.sqlite` unless one already exists.
  static func backUpBeforeFirstSync(_ database: any DatabaseWriter, to directory: URL) throws {
    try backUpOnce(database, named: firstSyncBackupName, to: directory)
  }

  /// Saves `<name>-<timestamp>.sqlite` unless one already exists.
  static func backUpOnce(_ database: any DatabaseWriter, named name: String, to directory: URL) throws {
    let existing = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
    guard !existing.contains(where: { $0.hasPrefix(name + "-") }) else { return }
    try Backup.copy(of: database, named: name, to: directory)
  }

  static let firstSyncBackupName = "synced-before-sync"

  /// How many records have never been sent to iCloud: all of them before the first upload.
  /// Needs the sync metadata attached (see `openBreveDatabase(at:syncContainerIdentifier:)`).
  public static func unsentRecordCount(db: Database) throws -> Int {
    try SyncMetadata.where { !$0._hasLastKnownServerRecord && !$0._isDeleted }.fetchCount(db)
  }

  /// The tables that sync.
  static let syncedTableNames = ["folders", "notes", "noteRevisions", "tags", "noteTags", "attachments"]

  /// Calls `onChange` (on the database's writer queue) after each transaction that changes a
  /// synced table, until the returned value is cancelled or released. Changes the sync engine
  /// writes itself (fetched from iCloud) are skipped: those happen inside CloudKit's delegate
  /// callbacks, where asking the engine to send crashes, and there's nothing to send anyway.
  public static func observeChanges(
    in database: any DatabaseWriter,
    onChange: @escaping @Sendable () -> Void
  ) -> AnyDatabaseCancellable {
    let observation = DatabaseRegionObservation(
      tracking: syncedTableNames.map { SQLRequest<Row>(sql: "SELECT * FROM \"\($0)\"") }
    )
    return observation.start(in: database) { error in
      reportIssue(error)
    } onChange: { _ in
      guard !SyncEngine.isSynchronizing else { return }
      onChange()
    }
  }
}

/// When the iCloud account signs out or changes, the sync engine deletes the synced data on
/// this Mac (it belongs to the old account and stays in iCloud). Keep a copy first, then let
/// that happen as usual.
final class AccountChangeBackup: SyncEngineDelegate {
  let database: any DatabaseWriter
  let backupDirectory: URL

  init(database: any DatabaseWriter, backupDirectory: URL) {
    self.database = database
    self.backupDirectory = backupDirectory
  }

  func syncEngine(_ syncEngine: SyncEngine, accountChanged changeType: CKSyncEngine.Event.AccountChange.ChangeType) async {
    switch changeType {
    case .signIn:
      break
    case .signOut, .switchAccounts:
      do {
        try Backup.copy(of: database, named: "synced-before-account-change", to: backupDirectory)
        try await syncEngine.deleteLocalData()
      } catch {
        // Without a backup, keep the data: it's better to have stale notes than none.
        reportIssue(error)
      }
    @unknown default:
      break
    }
  }
}

extension BreveSync {
  /// Calls `onChange` after each transaction that may have changed `syncOutbox`: a local change
  /// waiting to be pushed to the Breve server, or a push clearing it.
  ///
  /// GRDB counts any write to a synced table as possibly changing the outbox (the outbox
  /// triggers could fire), so this also fires after applying pulled changes. Check
  /// `ServerSyncEngine.pendingCount()` before pushing, or each sync would start another.
  public static func observeOutbox(
    in database: any DatabaseWriter,
    onChange: @escaping @Sendable () -> Void
  ) -> AnyDatabaseCancellable {
    DatabaseRegionObservation(tracking: SQLRequest<Row>(sql: #"SELECT * FROM "syncOutbox""#))
      .start(in: database) { error in
        reportIssue(error)
      } onChange: { _ in
        onChange()
      }
  }
}

// MARK: - Dependency

extension DependencyValues {
  /// The sync engine for synced.sqlite, or `nil` in previews and tests (and if it couldn't
  /// be created).
  public var breveSyncEngine: SyncEngine? {
    get { self[BreveSyncEngineKey.self] }
    set { self[BreveSyncEngineKey.self] = newValue }
  }
}

private enum BreveSyncEngineKey: DependencyKey {
  static let liveValue: SyncEngine? = nil
  static let testValue: SyncEngine? = nil
}
