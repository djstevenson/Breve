import Foundation
import SQLiteData
import Synchronization
import Testing

@testable import BreveCore

@Suite struct SyncSettingsTests {
  @Test func settingsRoundTrip() throws {
    let defaults = try #require(UserDefaults(suiteName: "SyncSettingsTests-\(UUID())"))
    #expect(SyncSettings.load(from: defaults) == SyncSettings(mode: .iCloud, serverURL: nil))
    let settings = SyncSettings(mode: .server, serverURL: URL(string: "http://mac.local:8080"))
    settings.save(to: defaults)
    #expect(SyncSettings.load(from: defaults) == settings)
    #expect(SyncSettings.credentialKey(for: try #require(settings.serverURL)) == "mac.local:8080")
    #expect(SyncSettings.credentialKey(for: try #require(URL(string: "https://breve.example.com"))) == "breve.example.com")
  }

  @Test func credentials() throws {
    let store = InMemoryCredentials()
    #expect(try store.token(for: "a") == nil)
    try store.setToken("t1", for: "a")
    try store.setToken("t2", for: "a")
    #expect(try store.token(for: "a") == "t2")
    try store.removeToken(for: "a")
    #expect(try store.token(for: "a") == nil)
  }

  @Test func switchingModesBacksUpAndResets() async throws {
    let directory = URL.temporaryDirectory.appending(path: "SyncSettingsTests-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try openBreveDatabase(at: nil)
    let backups = { () -> [String] in
      ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []).sorted()
    }

    // To the server for the first time: one backup, however often Breve launches.
    try ServerSyncEngine.prepare(for: .server, database: database, backupDirectory: directory)
    try ServerSyncEngine.prepare(for: .server, database: database, backupDirectory: directory)
    #expect(backups().count == 1 && backups()[0].hasPrefix("synced-before-server-sync-"))

    // After syncing with the server, going back to iCloud backs up and forgets the server state.
    let server = FakeSyncServer()
    let engine = try ServerSyncEngine(database: database, transport: server.device("A"), deviceName: "A")
    try await database.write { db in _ = try Note.create(in: nil, body: "# Tea", db: db) }
    try await engine.sync()
    #expect(try ServerSyncEngine.hasSynced(database))
    try ServerSyncEngine.prepare(for: .iCloud, database: database, backupDirectory: directory)
    #expect(backups().contains { $0.hasPrefix("synced-before-icloud-") })
    #expect(try !ServerSyncEngine.hasSynced(database))
    #expect(try await database.read { db in try RecordSeq.all.fetchCount(db) } == 0)
    // Off changes nothing.
    try ServerSyncEngine.prepare(for: .off, database: database, backupDirectory: directory)
    #expect(backups().count == 2)
  }

  @Test func outboxObservationSeesLocalChanges() async throws {
    let server = FakeSyncServer()
    let a = try TestMac("A", server: server)
    let b = try TestMac("B", server: server)
    let count = Mutex(0)
    let observer = BreveSync.observeOutbox(in: b.database) { count.withLock { $0 += 1 } }
    _ = try await a.write { db in try Note.create(in: nil, body: "# Tea", db: db) }
    try await a.sync()
    try await b.sync()
    // Pulling may fire it too (see `observeOutbox`), but leaves nothing to push.
    #expect(try await b.engine.pendingCount() == 0)
    let before = count.withLock { $0 }
    _ = try await b.write { db in try Note.create(in: nil, body: "# Mine", db: db) }
    #expect(count.withLock { $0 } > before)
    #expect(try await b.engine.pendingCount() == 1)
    withExtendedLifetime(observer) {}
  }
}
