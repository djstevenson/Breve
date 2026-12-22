import SQLiteData
import Testing

@testable import BreveCore

/// Smoke test: confirms the SQLiteData dependency resolves, links, and can open a database.
@Test func sqliteDataOpensInMemoryDatabase() throws {
  let database = try DatabaseQueue()
  let version = try database.read { db in
    try String.fetchOne(db, sql: "SELECT sqlite_version()")
  }
  #expect(version != nil)
}
