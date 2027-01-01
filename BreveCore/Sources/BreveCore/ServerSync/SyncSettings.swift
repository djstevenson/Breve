import Foundation
import Security
import SQLiteData
import Synchronization

/// Which sync synced.sqlite uses. Chosen in Settings; takes effect when Breve next launches.
public enum SyncMode: String, CaseIterable, Hashable, Sendable {
  case iCloud
  /// Our own Breve server (SYNC-API.md).
  case server
  case off
}

/// The sync mode and server address, kept in UserDefaults. (The token is in the Keychain:
/// see `CredentialStore`.)
public struct SyncSettings: Hashable, Sendable {
  public var mode: SyncMode
  public var serverURL: URL?

  public init(mode: SyncMode = .iCloud, serverURL: URL? = nil) {
    self.mode = mode
    self.serverURL = serverURL
  }

  static let modeKey = "syncMode"
  static let serverURLKey = "syncServerURL"

  public static func load(from defaults: UserDefaults = .standard) -> SyncSettings {
    SyncSettings(
      mode: defaults.string(forKey: modeKey).flatMap(SyncMode.init) ?? .iCloud,
      serverURL: defaults.string(forKey: serverURLKey).flatMap(URL.init(string:))
    )
  }

  public func save(to defaults: UserDefaults = .standard) {
    defaults.set(mode.rawValue, forKey: Self.modeKey)
    defaults.set(serverURL?.absoluteString, forKey: Self.serverURLKey)
  }

  /// The Keychain account for a server's token: its host and port, e.g. `localhost:8080`.
  public static func credentialKey(for url: URL) -> String {
    let host = url.host(percentEncoded: false) ?? url.absoluteString
    return url.port.map { "\(host):\($0)" } ?? host
  }
}

// MARK: - Device tokens

/// Where device tokens are kept, by server (`SyncSettings.credentialKey`).
public protocol CredentialStore: Sendable {
  func token(for server: String) throws -> String?
  func setToken(_ token: String, for server: String) throws
  func removeToken(for server: String) throws
}

public enum CredentialError: Error, Equatable {
  case keychain(OSStatus)
}

/// Tokens in the login Keychain, as generic passwords.
public struct KeychainCredentials: CredentialStore {
  static let service = "com.ytfc.Breve.sync"

  public init() {}

  private func query(_ server: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: server]
  }

  public func token(for server: String) throws -> String? {
    var query = query(server)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else { throw CredentialError.keychain(status) }
    return String(decoding: data, as: UTF8.self)
  }

  public func setToken(_ token: String, for server: String) throws {
    let data = Data(token.utf8)
    let status = SecItemUpdate(query(server) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var item = query(server)
      item[kSecValueData as String] = data
      item[kSecAttrLabel as String] = "Breve sync token (\(server))"
      let added = SecItemAdd(item as CFDictionary, nil)
      guard added == errSecSuccess else { throw CredentialError.keychain(added) }
    } else if status != errSecSuccess {
      throw CredentialError.keychain(status)
    }
  }

  public func removeToken(for server: String) throws {
    let status = SecItemDelete(query(server) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.keychain(status) }
  }
}

/// Tokens in memory, for tests and previews.
public final class InMemoryCredentials: CredentialStore {
  private let tokens = Mutex<[String: String]>([:])

  public init() {}

  public func token(for server: String) throws -> String? { tokens.withLock { $0[server] } }
  public func setToken(_ token: String, for server: String) throws { tokens.withLock { $0[server] = token } }
  public func removeToken(for server: String) throws { tokens.withLock { $0[server] = nil } }
}

// MARK: - Switching modes

extension ServerSyncEngine {
  /// Whether this database has finished a first sync with the server.
  public static func hasSynced(_ database: any DatabaseReader) throws -> Bool {
    try database.read { db in try SyncState.cursor(db) != nil }
  }

  /// What switching to `mode` needs before sync starts, run at launch:
  /// - **Breve server, never synced:** a backup (`synced-before-server-sync`), once.
  /// - **iCloud, after using the server:** a backup (`synced-before-icloud`), then this Mac
  ///   forgets its server sync state, so a later return to the server starts with a fresh
  ///   first-sync merge.
  static func prepare(for mode: SyncMode, database: any DatabaseWriter, backupDirectory: URL) throws {
    switch mode {
    case .server:
      guard try !hasSynced(database) else { return }
      try BreveSync.backUpOnce(database, named: "synced-before-server-sync", to: backupDirectory)
    case .iCloud:
      guard try hasSynced(database) else { return }
      try Backup.copy(of: database, named: "synced-before-icloud", to: backupDirectory)
      try database.write { db in
        try OutboxEntry.delete().execute(db)
        try RecordSeq.delete().execute(db)
        try PendingAttachment.delete().execute(db)
        try SyncState.setCursor(nil, db)
        try SyncState.setServerID(nil, db)
      }
    case .off:
      break
    }
  }
}
