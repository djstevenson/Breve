import Foundation
import SQLiteData

/// A note matching a search.
public struct SearchHit: Hashable, Identifiable, Sendable {
  public struct ID: Hashable, Sendable {
    public let store: StoreKind
    public let noteID: Note.ID
  }

  public let store: StoreKind
  public let noteID: Note.ID
  public let title: String
  /// An excerpt of the body. Matches are wrapped in `Search.highlightStart` and
  /// `Search.highlightEnd`, for the UI to turn into styled text.
  public let snippet: String
  /// FTS5 bm25 rank: lower (more negative) is a better match.
  public let rank: Double

  public var id: ID { ID(store: store, noteID: noteID) }
}

public enum Search {
  /// Marks the start of a match in `SearchHit.snippet` (a control character that can't appear
  /// in typed text).
  public static let highlightStart = "\u{2}"
  /// Marks the end of a match in `SearchHit.snippet`.
  public static let highlightEnd = "\u{3}"

  /// Converts what the user typed into a safe FTS5 query: every word must match, each word is
  /// quoted (so FTS5 syntax like `AND`, `-` or `:` is treated as text), and the last word
  /// matches as a prefix so results appear while typing.
  ///
  /// Returns `nil` if there's nothing to search for.
  public static func ftsQuery(from input: String) -> String? {
    let words = input.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return nil }
    let quoted = words.map { "\"" + $0.replacing("\"", with: "\"\"") + "\"" }
    return quoted.joined(separator: " ") + "*"
  }

  /// Plain-text search of one store. Trashed notes are excluded.
  public static func plain(
    _ input: String,
    store: StoreKind,
    limit: Int = 100,
    db: Database
  ) throws -> [SearchHit] {
    guard let query = ftsQuery(from: input) else { return [] }
    return try NoteText
      .where { $0.match(query) }
      .join(Note.all) { $0.noteID.eq($1.id) }
      .where { !$1.isTrashed }
      .order { text, _ in text.rank }
      .limit(limit)
      .select {
        SearchRow.Columns(
          noteID: $1.id,
          title: $1.title,
          snippet: $0.body.snippet(highlightStart, highlightEnd, "…", 16),
          rank: $0.rank
        )
      }
      .fetchAll(db)
      .map {
        SearchHit(store: store, noteID: $0.noteID, title: $0.title, snippet: $0.snippet, rank: $0.rank ?? 0)
      }
  }

  /// Plain-text search of both stores, merged by rank.
  public static func plain(
    _ input: String,
    in databases: BreveDatabases,
    limit: Int = 100
  ) async throws -> [SearchHit] {
    async let synced = databases.synced.read { db in
      try plain(input, store: .iCloud, limit: limit, db: db)
    }
    async let local = databases.local.read { db in
      try plain(input, store: .local, limit: limit, db: db)
    }
    return try await Array((synced + local).sorted { $0.rank < $1.rank }.prefix(limit))
  }
}

@Selection
nonisolated struct SearchRow {
  let noteID: Note.ID
  let title: String
  let snippet: String
  let rank: Double?
}
