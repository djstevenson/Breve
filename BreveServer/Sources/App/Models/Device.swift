import Fluent
import Vapor

/// A device allowed to sync (a Mac, later an iPhone), with the hash of its token.
///
/// Fluent models are classes whose stored properties are property wrappers naming the
/// column. Fluent mutates them internally, hence `@unchecked Sendable` (the pattern Vapor's
/// own templates use).
final class Device: Model, @unchecked Sendable {
  static let schema = "devices"

  @ID(key: .id) var id: UUID?
  @Field(key: "name") var name: String
  @Field(key: "token_hash") var tokenHash: String
  /// Set by Fluent when the row is created.
  @Timestamp(key: "created_at", on: .create) var createdAt: Date?
  @OptionalField(key: "last_seen_at") var lastSeenAt: Date?
  @OptionalField(key: "revoked_at") var revokedAt: Date?

  init() {}

  init(id: UUID? = nil, name: String, tokenHash: String) {
    self.id = id
    self.name = name
    self.tokenHash = tokenHash
  }
}

/// `Authenticatable` lets `request.auth` hold a device once its token checks out.
extension Device: Authenticatable {}

/// Server-wide state: a single row with id 1.
final class ServerState: Model, @unchecked Sendable {
  static let schema = "server_state"

  @ID(custom: "id", generatedBy: .user) var id: Int?
  @Field(key: "purged_through_seq") var purgedThroughSeq: Int64

  init() {}

  init(purgedThroughSeq: Int64) {
    self.id = 1
    self.purgedThroughSeq = purgedThroughSeq
  }
}
