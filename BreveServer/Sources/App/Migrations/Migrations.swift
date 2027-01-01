import Fluent
import SQLKit

// The database schema. Each migration has a `prepare` (apply) and a `revert` (undo); tests
// revert and re-apply them all to start from an empty database.

/// The one sequence every record's `seq` comes from, so seqs are unique across all tables
/// and increase with every accepted write. Gaps are fine (a rolled-back push uses numbers).
struct CreateChangeSequence: AsyncMigration {
  func prepare(on database: any Database) async throws {
    try await (database as! any SQLDatabase).raw("CREATE SEQUENCE change_seq AS BIGINT").run()
  }

  func revert(on database: any Database) async throws {
    try await (database as! any SQLDatabase).raw("DROP SEQUENCE change_seq").run()
  }
}

/// A single row of server-wide state.
struct CreateServerState: AsyncMigration {
  func prepare(on database: any Database) async throws {
    try await database.schema(ServerState.schema)
      .field("id", .int, .identifier(auto: false))
      // Tombstones up to this seq have been purged; pulls from before it get 410 Gone.
      .field("purged_through_seq", .int64, .required, .sql(.default(0)))
      .create()
    // Raw SQL, not the model: the model has columns that later migrations add.
    try await (database as! any SQLDatabase).raw("INSERT INTO server_state (id, purged_through_seq) VALUES (1, 0)").run()
  }

  func revert(on database: any Database) async throws {
    try await database.schema(ServerState.schema).delete()
  }
}

/// The server's identity (`InfoResponse.serverID`): random, made once when the database is
/// created. A pg_dump restore keeps it; a fresh database gets a new one, which tells Macs
/// that their cursors no longer mean anything.
struct AddServerID: AsyncMigration {
  func prepare(on database: any Database) async throws {
    try await (database as! any SQLDatabase)
      .raw("ALTER TABLE server_state ADD COLUMN server_id uuid NOT NULL DEFAULT gen_random_uuid()").run()
  }

  func revert(on database: any Database) async throws {
    try await (database as! any SQLDatabase).raw("ALTER TABLE server_state DROP COLUMN server_id").run()
  }
}

struct CreateDevices: AsyncMigration {
  func prepare(on database: any Database) async throws {
    try await database.schema(Device.schema)
      .id()
      .field("name", .string, .required)
      // SHA-256 of the token, hex; the token itself is never stored.
      .field("token_hash", .string, .required)
      .unique(on: "token_hash")
      .field("created_at", .datetime)
      .field("last_seen_at", .datetime)
      .field("revoked_at", .datetime)
      .create()
  }

  func revert(on database: any Database) async throws {
    try await database.schema(Device.schema).delete()
  }
}

/// One table per record kind (see SYNC-API.md), each with the kind's fields plus the sync
/// metadata. The fields are nullable because a tombstone keeps only its metadata. There are
/// no foreign keys between record tables: records may arrive in any order.
struct CreateRecordTables: AsyncMigration {
  /// Each table and its own fields.
  static let tables: [(name: String, fields: [(String, DatabaseSchema.DataType)])] = [
    ("folders", [("parent_id", .uuid), ("name", .string)]),
    ("tags", [("name", .string)]),
    ("notes", [
      ("folder_id", .uuid), ("body", .string), ("created_at", .datetime), ("modified_at", .datetime),
      ("is_trashed", .bool), ("trashed_at", .datetime),
    ]),
    ("note_tags", [("note_id", .uuid), ("tag_id", .uuid)]),
    ("revisions", [("note_id", .uuid), ("body", .string), ("created_at", .datetime), ("device_name", .string)]),
    ("attachments", [
      ("note_id", .uuid), ("filename", .string), ("uti", .string), ("created_at", .datetime),
      ("sha256", .string), ("size", .int64),
    ]),
  ]

  func prepare(on database: any Database) async throws {
    let sql = database as! any SQLDatabase
    for table in Self.tables {
      var builder = database.schema(table.name)
        .id()
        .field("seq", .int64, .required)
        .field("changed_at", .datetime, .required)
        .field("deleted", .bool, .required)
        .field("device_id", .uuid, .required)
        // When the server stored this version: tombstones are purged by this, not by the
        // device's clock.
        .field("stored_at", .datetime, .required)
      for (name, type) in table.fields {
        builder = builder.field(FieldKey(stringLiteral: name), type)
      }
      try await builder.create()
      // Pulls read `seq > after ORDER BY seq`; Fluent's schema builder can't make indexes,
      // so use SQLKit.
      try await sql.create(index: "\(table.name)_seq").on(table.name).column("seq").run()
    }
  }

  func revert(on database: any Database) async throws {
    for table in Self.tables.reversed() {
      try await database.schema(table.name).delete()
    }
  }
}
