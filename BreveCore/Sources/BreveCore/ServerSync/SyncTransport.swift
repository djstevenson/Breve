import BreveSyncAPI
import Foundation

/// How the sync engine talks to the server: the endpoints of SYNC-API.md. `HTTPSyncTransport`
/// is the real one; tests use an in-memory server.
public protocol SyncTransport: Sendable {
  func info() async throws -> InfoResponse
  func pull(after: Int64, limit: Int) async throws -> ChangesResponse
  func snapshot(page: String?, limit: Int) async throws -> SnapshotResponse
  func push(_ changes: [PushChange]) async throws -> PushResponse
  func hasBlob(_ sha256: String) async throws -> Bool
  func putBlob(_ data: Data, sha256: String) async throws
  func blob(_ sha256: String) async throws -> Data
}

/// Server answers the engine handles specially.
public enum SyncTransportError: Error, Equatable, Sendable {
  /// 401: the token is unknown or revoked.
  case unauthorized
  /// 410: the server has purged changes after our cursor; take a fresh snapshot.
  case gone
  /// 404 for a blob.
  case notFound
  /// Any other failure, with the server's reason if it gave one.
  case server(status: Int, reason: String)
}
