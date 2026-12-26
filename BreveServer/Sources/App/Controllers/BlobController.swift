import BreveSyncAPI
import Vapor

/// `PUT`, `GET` (and so `HEAD`) `/v1/blobs/{sha256}`: attachment bytes, by their hash.
struct BlobController: RouteCollection {
  func boot(routes: any RoutesBuilder) throws {
    // `:sha256` is a path parameter, read with `request.parameters`.
    let blob = routes.grouped("blobs", ":sha256")
    // Collect the whole body (up to the limit) before the handler runs, so it can be hashed.
    blob.on(.PUT, body: .collect(maxSize: ByteCount(value: SyncAPI.maximumBlobSize)), use: put)
    // Vapor answers HEAD with the GET route minus the body, so the app can ask whether a blob
    // is here (and its Content-Length) without downloading it.
    blob.get(use: get)
  }

  @Sendable
  func put(request: Request) async throws -> HTTPStatus {
    let sha256 = try self.sha256(request)
    guard let body = request.body.data else { throw Abort(.badRequest, reason: "No body.") }
    let blobs = request.application.blobs
    // Hashing and writing up to 50 MB would block the event loop, so do it on the thread pool.
    try await request.application.threadPool.runIfActive { try blobs.store(body, as: sha256) }
    return .noContent
  }

  @Sendable
  func get(request: Request) async throws -> Response {
    let sha256 = try self.sha256(request)
    let blobs = request.application.blobs
    guard blobs.exists(sha256) else { throw Abort(.notFound, reason: "No blob \(sha256).") }
    // Streams the file in chunks rather than loading it into memory.
    return try await request.fileio.asyncStreamFile(at: blobs.url(for: sha256).path(percentEncoded: false), mediaType: .binary)
  }

  private func sha256(_ request: Request) throws -> String {
    guard let sha256 = request.parameters.get("sha256"), SyncRecord.isSHA256(sha256) else {
      throw Abort(.badRequest, reason: "Not a SHA-256 (64 lowercase hex characters).")
    }
    return sha256
  }
}
