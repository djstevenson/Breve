import Foundation
import SQLiteData
import Synchronization

/// An exact-substring or regex search, which reports every matching line.
public struct LineQuery: Hashable, Sendable {
  public enum Kind: Hashable, Sendable {
    /// The text exactly as typed (case-insensitive unless `matchCase`).
    case exact
    /// An ICU regular expression (`NSRegularExpression` syntax). `^` and `$` match at line
    /// boundaries.
    case regex
  }

  public var text: String
  public var kind: Kind
  public var matchCase: Bool

  public init(_ text: String, kind: Kind, matchCase: Bool = false) {
    self.text = text
    self.kind = kind
    self.matchCase = matchCase
  }
}

/// One line of a note that matches a `LineQuery`.
public struct LineMatch: Hashable, Sendable {
  /// 1-based line number. Lines end at `\n`, `\r\n` or `\r`, as in the editor.
  public let line: Int
  /// The line, shortened around the first match if it's long. Leading whitespace is removed.
  public let text: String
  /// The matches within `text`, as UTF-16 offsets.
  public let ranges: [Range<Int>]
  /// The first match within the full line, as UTF-16 offsets from the start of the line
  /// (CodeMirror counts columns the same way).
  public let firstMatch: Range<Int>

  /// `text` with each match wrapped in `Search.highlightStart` / `Search.highlightEnd`.
  public var markedText: String {
    let utf16 = Array(text.utf16)
    var result: [UInt16] = []
    var position = 0
    for range in ranges {
      result += utf16[position..<range.lowerBound]
      result += Search.highlightStart.utf16
      result += utf16[range]
      result += Search.highlightEnd.utf16
      position = range.upperBound
    }
    result += utf16[position...]
    return String(decoding: result, as: UTF16.self)
  }
}

/// The matching lines of one note.
public struct NoteMatches: Identifiable, Hashable, Sendable {
  public let store: StoreKind
  public let noteID: Note.ID
  public let title: String
  public let modifiedAt: Date
  /// Matching lines, up to `Search.maximumLinesPerNote`.
  public let lines: [LineMatch]
  /// How many lines match, including any not in `lines`.
  public let totalLineCount: Int

  public var id: SearchHit.ID { SearchHit.ID(store: store, noteID: noteID) }
}

public enum SearchError: Error, Equatable, LocalizedError {
  case invalidPattern(String)

  public var errorDescription: String? {
    switch self {
    case .invalidPattern(let message): message
    }
  }
}

extension Search {
  /// The most matching lines kept per note.
  public static let maximumLinesPerNote = 50
  /// Lines longer than this (in UTF-16 units) are shortened around the first match.
  static let maximumLineLength = 200

  /// Exact or regex search of one store: untrashed notes with at least one matching line,
  /// most recently modified first.
  ///
  /// - Parameter isCancelled: Checked between notes; the search throws `CancellationError`
  ///   once it returns `true`.
  public static func lines(
    _ query: LineQuery,
    store: StoreKind,
    limit: Int = 500,
    isCancelled: () -> Bool = { false },
    db: Database
  ) throws -> [NoteMatches] {
    guard let matcher = try LineMatcher(query) else { return [] }

    // A trigram index lookup narrows the notes to scan, but only works for 3+ characters.
    // Shorter queries and regexes scan every note.
    let candidates: QueryCursor<CandidateRow>
    if query.kind == .exact, query.text.unicodeScalars.count >= 3 {
      let phrase = "\"" + query.text.replacing("\"", with: "\"\"") + "\""
      candidates = try NoteTrigram
        .where { $0.match(phrase) }
        .join(Note.all) { $0.noteID.eq($1.id) }
        .where { !$1.isTrashed }
        .order { $1.modifiedAt.desc() }
        .select { CandidateRow.Columns(noteID: $1.id, title: $1.title, body: $1.body, modifiedAt: $1.modifiedAt) }
        .fetchCursor(db)
    } else {
      candidates = try Note
        .where { !$0.isTrashed }
        .order { $0.modifiedAt.desc() }
        .select { CandidateRow.Columns(noteID: $0.id, title: $0.title, body: $0.body, modifiedAt: $0.modifiedAt) }
        .fetchCursor(db)
    }

    var results: [NoteMatches] = []
    while results.count < limit, let row = try candidates.next() {
      if isCancelled() { throw CancellationError() }
      let (lines, total) = matchingLines(in: row.body, matcher: matcher)
      guard total > 0 else { continue }
      results.append(
        NoteMatches(
          store: store,
          noteID: row.noteID,
          title: row.title,
          modifiedAt: row.modifiedAt,
          lines: lines,
          totalLineCount: total
        )
      )
    }
    return results
  }

  /// Exact or regex search of both stores, most recently modified first. Cancelling the
  /// calling task stops the scan.
  public static func lines(
    _ query: LineQuery,
    in databases: BreveDatabases,
    limit: Int = 500
  ) async throws -> [NoteMatches] {
    // Report a bad pattern before touching the databases.
    guard try LineMatcher(query) != nil else { return [] }
    let flag = CancellationFlag()
    return try await withTaskCancellationHandler {
      async let synced = databases.synced.read { db in
        try lines(query, store: .iCloud, limit: limit, isCancelled: flag.isSet, db: db)
      }
      async let local = databases.local.read { db in
        try lines(query, store: .local, limit: limit, isCancelled: flag.isSet, db: db)
      }
      let merged = try await (synced + local).sorted { $0.modifiedAt > $1.modifiedAt }
      return Array(merged.prefix(limit))
    } onCancel: {
      flag.set()
    }
  }

  /// Finds the lines of `body` containing a match. Returns up to `maximumLinesPerNote` lines
  /// and the total number of matching lines.
  static func matchingLines(in body: String, matcher: LineMatcher) -> ([LineMatch], Int) {
    let text = body as NSString
    let matches = matcher.matches(in: text)
    guard !matches.isEmpty else { return ([], 0) }

    // Line start offsets (UTF-16). A line ends at \n, \r\n or \r.
    var lineStarts = [0]
    var index = 0
    while index < text.length {
      let unit = text.character(at: index)
      if unit == 0x0D, index + 1 < text.length, text.character(at: index + 1) == 0x0A {
        index += 2
        lineStarts.append(index)
      } else if unit == 0x0A || unit == 0x0D {
        index += 1
        lineStarts.append(index)
      } else {
        index += 1
      }
    }

    func lineEnd(_ line: Int) -> Int {
      var end = line + 1 < lineStarts.count ? lineStarts[line + 1] : text.length
      while end > lineStarts[line], [0x0A, 0x0D].contains(text.character(at: end - 1)) { end -= 1 }
      return end
    }

    // Group matches by line (matches are in order, so a forward scan suffices).
    var grouped: [(line: Int, ranges: [NSRange])] = []
    var line = 0
    for match in matches {
      while line + 1 < lineStarts.count, lineStarts[line + 1] <= match.location { line += 1 }
      // A match running past the end of its line (a regex can match \n) is cut at the line end.
      let end = min(NSMaxRange(match), lineEnd(line))
      let clipped = NSRange(location: match.location, length: end - match.location)
      if grouped.last?.line == line {
        grouped[grouped.count - 1].ranges.append(clipped)
      } else {
        grouped.append((line, [clipped]))
      }
    }

    let lines = grouped.prefix(maximumLinesPerNote).map { line, ranges in
      makeLineMatch(
        line: line,
        start: lineStarts[line],
        end: lineEnd(line),
        ranges: ranges,
        text: text
      )
    }
    return (lines, grouped.count)
  }

  private static func makeLineMatch(
    line: Int,
    start: Int,
    end: Int,
    ranges: [NSRange],
    text: NSString
  ) -> LineMatch {
    let first = ranges[0]
    // Skip leading whitespace, then shorten long lines to a window around the first match.
    var windowStart = start
    while windowStart < first.location,
      let scalar = Unicode.Scalar(text.character(at: windowStart)),
      scalar.properties.isWhitespace
    {
      windowStart += 1
    }
    var prefix = ""
    if first.location - windowStart > 40, end - windowStart > maximumLineLength {
      windowStart = first.location - 20
      prefix = "…"
    }
    var windowEnd = min(end, windowStart + maximumLineLength)
    var suffix = windowEnd < end ? "…" : ""
    // Don't cut a surrogate pair in half.
    if windowStart > start, UTF16.isTrailSurrogate(text.character(at: windowStart)) { windowStart -= 1 }
    if windowEnd < end, UTF16.isTrailSurrogate(text.character(at: windowEnd)) { windowEnd += 1 }
    if windowEnd >= end { suffix = "" }

    let window = text.substring(with: NSRange(location: windowStart, length: windowEnd - windowStart))
    let offset = prefix.utf16.count - windowStart
    let visible = ranges.compactMap { range -> Range<Int>? in
      let lower = max(range.location, windowStart)
      let upper = min(NSMaxRange(range), windowEnd)
      return lower < upper ? (lower + offset)..<(upper + offset) : nil
    }
    return LineMatch(
      line: line + 1,
      text: prefix + window + suffix,
      ranges: visible,
      firstMatch: (first.location - start)..<(NSMaxRange(first) - start)
    )
  }
}

/// Finds matches of a `LineQuery` in a note body.
struct LineMatcher {
  private enum Pattern {
    case literal(String, NSString.CompareOptions)
    case regex(NSRegularExpression)
  }

  private let pattern: Pattern

  /// Returns `nil` for an empty query. Throws `SearchError.invalidPattern` for a bad regex.
  init?(_ query: LineQuery) throws {
    guard !query.text.isEmpty else { return nil }
    switch query.kind {
    case .exact:
      pattern = .literal(query.text, query.matchCase ? [.literal] : [.literal, .caseInsensitive])
    case .regex:
      var options: NSRegularExpression.Options = [.anchorsMatchLines]
      if !query.matchCase { options.insert(.caseInsensitive) }
      do {
        pattern = .regex(try NSRegularExpression(pattern: query.text, options: options))
      } catch {
        throw SearchError.invalidPattern("Invalid regular expression")
      }
    }
  }

  /// Non-empty matches, in order.
  func matches(in text: NSString) -> [NSRange] {
    let whole = NSRange(location: 0, length: text.length)
    switch pattern {
    case .literal(let needle, let options):
      var found: [NSRange] = []
      var searchRange = whole
      while searchRange.length > 0 {
        let range = text.range(of: needle, options: options, range: searchRange)
        guard range.location != NSNotFound, range.length > 0 else { break }
        found.append(range)
        searchRange = NSRange(location: NSMaxRange(range), length: whole.length - NSMaxRange(range))
      }
      return found
    case .regex(let regex):
      return regex.matches(in: text as String, range: whole)
        .map(\.range)
        .filter { $0.length > 0 }
    }
  }
}

@Selection
nonisolated struct CandidateRow {
  let noteID: Note.ID
  let title: String
  let body: String
  let modifiedAt: Date
}

/// Set when the searching task is cancelled; read from the database thread.
private final class CancellationFlag: Sendable {
  private let value = Mutex(false)
  func set() { value.withLock { $0 = true } }
  func isSet() -> Bool { value.withLock { $0 } }
}
