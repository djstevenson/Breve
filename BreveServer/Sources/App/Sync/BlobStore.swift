import BreveSyncAPI
import Crypto
import Foundation
import NIOCore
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

  /// Stores `bytes` as `sha256`, after checking they hash to it. Atomic: the bytes go to a
  /// temporary file which is then renamed, so a reader never sees half a blob.
  /// - Throws: 400 if the hash doesn't match.
  func store(_ bytes: ByteBuffer, as sha256: String) throws {
    let actual = SHA256.hash(data: bytes.readableBytesView).map { String(format: "%02x", $0) }.joined()
    guard actual == sha256 else {
      throw Abort(.badRequest, reason: "The body's SHA-256 is \(actual), not \(sha256).")
    }
    if exists(sha256) { return }  // Same hash, same bytes: nothing to do.
    let destination = url(for: sha256)
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    // `.atomic` writes to a temporary file beside the destination and renames it.
    try Data(bytes.readableBytesView).write(to: destination, options: .atomic)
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
