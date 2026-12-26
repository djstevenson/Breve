import Foundation
import Vapor

/// Attachment bytes, stored as files named by their SHA-256: `<directory>/ab/cd/<sha256>`.
/// Postgres only holds the attachment records.
struct BlobStore: Sendable {
  let directory: URL

  /// Where the blob would be stored.
  func url(for sha256: String) -> URL {
    let a = sha256.prefix(2)
    let b = sha256.dropFirst(2).prefix(2)
    return directory.appending(path: "\(a)/\(b)/\(sha256)", directoryHint: .notDirectory)
  }

  func exists(_ sha256: String) -> Bool {
    FileManager.default.fileExists(atPath: url(for: sha256).path(percentEncoded: false))
  }
}

extension Application {
  private struct BlobStoreKey: StorageKey {
    typealias Value = BlobStore
  }

  /// The blob store, set up in `configure`. `Application.storage` is Vapor's place for
  /// app-wide services.
  var blobs: BlobStore {
    get {
      guard let store = storage[BlobStoreKey.self] else { fatalError("configure(_:) didn't set up the blob store") }
      return store
    }
    set { storage[BlobStoreKey.self] = newValue }
  }
}
