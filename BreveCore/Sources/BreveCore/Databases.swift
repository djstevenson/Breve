import Foundation
import SQLiteData

/// Which database a folder or note lives in. Sync is decided by store, never per item.
public enum StoreKind: String, CaseIterable, Hashable, Sendable {
  /// synced.sqlite — synced with iCloud (from milestone 4).
  case iCloud
  /// local.sqlite — never leaves this Mac.
  case local
}

/// The app's two databases. They share a schema; rows never reference the other database.
public struct BreveDatabases: Sendable {
  public var synced: any DatabaseWriter
  public var local: any DatabaseWriter

  public init(synced: any DatabaseWriter, local: any DatabaseWriter) {
    self.synced = synced
    self.local = local
  }

  public subscript(store: StoreKind) -> any DatabaseWriter {
    switch store {
    case .iCloud: synced
    case .local: local
    }
  }

  /// Where the live app keeps its databases: `Application Support/Breve`.
  public static var liveDirectory: URL {
    URL.applicationSupportDirectory.appending(path: "Breve", directoryHint: .isDirectory)
  }

  /// Two migrated in-memory databases, for tests and previews.
  public static func inMemory() throws -> BreveDatabases {
    BreveDatabases(synced: try openBreveDatabase(at: nil), local: try openBreveDatabase(at: nil))
  }
}

/// Opens (creating if needed) and migrates a Breve database, then installs its triggers.
///
/// - Parameters:
///   - url: The file to open, or `nil` for an in-memory database.
///   - syncContainerIdentifier: For the database that syncs: attaches the sync engine's
///     metadata to every connection, so `BreveSync.unsentRecordCount` can read it.
public func openBreveDatabase(at url: URL?, syncContainerIdentifier: String? = nil) throws -> any DatabaseWriter {
  var configuration = Configuration()
  configuration.foreignKeysEnabled = true
  if let syncContainerIdentifier {
    configuration.prepareDatabase { db in
      // Only needed for sync progress, so the database opens even if this fails. (The sync
      // engine attaches it to the writer itself in any case.)
      try? db.attachMetadatabase(containerIdentifier: syncContainerIdentifier)
    }
  }
  let database: any DatabaseWriter =
    if let url {
      try SQLiteData.defaultDatabase(path: url.path(percentEncoded: false), configuration: configuration)
    } else {
      try DatabaseQueue(configuration: configuration)
    }
  try migrateBreveDatabase(database, backupName: url?.deletingPathExtension().lastPathComponent, backupDirectory: url.map(backupDirectory(for:)))
  // Temporary triggers live on the connection that creates them. All writes go through the
  // writer connection, so installing them once here covers every write.
  try database.write { db in try installTriggers(db) }
  return database
}

/// Where copies of the database at `url` go: a Backups folder next to it.
func backupDirectory(for url: URL) -> URL {
  url.deletingLastPathComponent().appending(path: "Backups", directoryHint: .isDirectory)
}

/// Migrates a Breve database. If it already has data and a migration is pending, a copy is
/// first saved to `backupDirectory` as `<backupName>-before-update-<timestamp>.sqlite`.
func migrateBreveDatabase(_ database: any DatabaseWriter, backupName: String?, backupDirectory: URL?) throws {
  let migrator = DatabaseMigrator.breve
  if let backupName, let backupDirectory {
    let completed = try database.read { db in try migrator.completedMigrations(db) }
    if !completed.isEmpty, completed.count < migrator.migrations.count {
      try Backup.copy(of: database, named: backupName + "-before-update", to: backupDirectory)
    }
  }
  try migrator.migrate(database)
}

/// Keeps the `noteTexts` and `noteTrigrams` full-text indexes in step with `notes`.
/// Temporary triggers aren't part of the schema, so they're never synced.
///
/// Each note's rows in the indexes have the rowid of its row in `noteSearchKeys`, so they're
/// found through an index (FTS5 can't index `noteID` itself).
func installTriggers(_ db: Database) throws {
  let key = #"(SELECT max("id") FROM "noteSearchKeys" WHERE "noteID" = "#
  try db.execute(sql: """
    CREATE TEMP TRIGGER "breve_notes_search_insert" AFTER INSERT ON "notes" BEGIN
      INSERT INTO "noteSearchKeys" ("noteID") VALUES (new."id");
      INSERT INTO "noteTexts" ("rowid", "noteID", "title", "body")
        VALUES (\(key)new."id"), new."id", new."title", new."body");
      INSERT INTO "noteTrigrams" ("rowid", "noteID", "body")
        VALUES (\(key)new."id"), new."id", new."body");
    END;

    CREATE TEMP TRIGGER "breve_notes_search_update" AFTER UPDATE OF "title", "body" ON "notes" BEGIN
      UPDATE "noteTexts" SET "title" = new."title", "body" = new."body"
        WHERE "rowid" = \(key)new."id");
      UPDATE "noteTrigrams" SET "body" = new."body"
        WHERE "rowid" = \(key)new."id");
    END;

    CREATE TEMP TRIGGER "breve_notes_search_delete" AFTER DELETE ON "notes" BEGIN
      DELETE FROM "noteTexts" WHERE "rowid" = \(key)old."id");
      DELETE FROM "noteTrigrams" WHERE "rowid" = \(key)old."id");
      DELETE FROM "noteSearchKeys" WHERE "noteID" = old."id";
    END;
    """)
}

// MARK: - Dependency

extension DependencyValues {
  /// Both Breve databases. Set by `bootstrapDatabase()`.
  public var breveDatabases: BreveDatabases {
    get { self[BreveDatabasesKey.self] }
    set { self[BreveDatabasesKey.self] = newValue }
  }

  /// Opens both databases and installs them as dependencies.
  ///
  /// Live: `Application Support/Breve/{synced,local}.sqlite`. Previews and tests: in memory.
  /// `defaultDatabase` is set to the synced database.
  ///
  /// The iCloud sync engine is created only when `syncMode` is `.iCloud`; the app starts the
  /// Breve server's engine itself (it needs the server address and token).
  public mutating func bootstrapDatabase(syncMode: SyncMode = .iCloud) throws {
    let databases: BreveDatabases
    if context == .live {
      let directory = BreveDatabases.liveDirectory
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      databases = BreveDatabases(
        synced: try openBreveDatabase(
          at: directory.appending(path: "synced.sqlite"),
          syncContainerIdentifier: BreveSync.containerIdentifier
        ),
        local: try openBreveDatabase(at: directory.appending(path: "local.sqlite"))
      )
      withErrorReporting { try Backup.prune(directory.appending(path: "Backups", directoryHint: .isDirectory)) }
    } else {
      databases = try .inMemory()
    }
    breveDatabases = databases
    defaultDatabase = databases.synced
    if context == .live {
      let backups = BreveDatabases.liveDirectory.appending(path: "Backups", directoryHint: .isDirectory)
      withErrorReporting { try ServerSyncEngine.prepare(for: syncMode, database: databases.synced, backupDirectory: backups) }
    }
    if context == .live, syncMode == .iCloud {
      // If sync can't start, report it and carry on without sync rather than not launching.
      let directory = BreveDatabases.liveDirectory
      let engine = withErrorReporting {
        try BreveSync.makeEngine(
          for: databases.synced,
          backupDirectory: directory.appending(path: "Backups", directoryHint: .isDirectory)
        )
      }
      if let engine {
        breveSyncEngine = engine
        defaultSyncEngine = engine
      }
    }
  }
}

private enum BreveDatabasesKey: DependencyKey {
  static var liveValue: BreveDatabases {
    reportIssue("'breveDatabases' was used before 'bootstrapDatabase()' was called.")
    return testValue
  }

  static var testValue: BreveDatabases {
    do {
      return try .inMemory()
    } catch {
      // In-memory databases only fail to open if SQLite itself is broken.
      fatalError("Could not open in-memory databases: \(error)")
    }
  }
}
