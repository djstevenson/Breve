import BreveSyncAPI
import Vapor

/// `GET /v1/changes` (pull), `POST /v1/changes` (push) and `GET /v1/snapshot`.
struct ChangesController: RouteCollection {
  /// Big enough for a full push: 1000 notes of up to 50 KB each, uncompressed.
  static let maximumPushBody: ByteCount = "64mb"

  func boot(routes: any RoutesBuilder) throws {
    routes.get("changes", use: pull)
    // Vapor collects request bodies up to 16 KB by default; a push needs much more.
    routes.on(.POST, "changes", body: .collect(maxSize: Self.maximumPushBody), use: push)
    routes.get("snapshot", use: snapshot)
  }

  @Sendable
  func pull(request: Request) async throws -> ChangesResponse {
    let after = try request.query.get(Int64?.self, at: SyncAPI.Query.after) ?? 0
    return try await store(request).pull(after: after, limit: pageSize(request))
  }

  @Sendable
  func push(request: Request) async throws -> PushResponse {
    let body = try request.content.decode(PushRequest.self)
    let (results, latestSeq) = try await store(request).push(body.changes, from: try request.device)
    // The transaction has committed, so the changes are there to pull: tell every device.
    if let latestSeq {
      await request.application.events.broadcast(.changed(seq: latestSeq))
    }
    return PushResponse(results: results)
  }

  @Sendable
  func snapshot(request: Request) async throws -> SnapshotResponse {
    let page = try request.query.get(String?.self, at: SyncAPI.Query.page)
    return try await store(request).snapshot(page: page, limit: pageSize(request))
  }

  private func store(_ request: Request) -> RecordStore {
    RecordStore(db: request.db, blobs: request.application.blobs)
  }

  /// `limit`, defaulting and capped as SYNC-API.md says.
  private func pageSize(_ request: Request) throws -> Int {
    let limit = try request.query.get(Int?.self, at: SyncAPI.Query.limit) ?? SyncAPI.defaultPageSize
    return min(max(limit, 1), SyncAPI.maximumPageSize)
  }
}
