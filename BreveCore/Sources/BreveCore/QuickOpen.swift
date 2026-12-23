import Foundation
import SQLiteData

// Quick Open (⌘P): jump to a note by typing part of its title. Titles are fuzzy-matched: the
// query's characters must appear in order, and matches at word starts and runs of consecutive
// characters rank higher.

/// A note as Quick Open lists it.
@Selection
public nonisolated struct QuickOpenNote: Hashable, Identifiable, Sendable {
  public let id: Note.ID
  public let folderID: Folder.ID?
  public let title: String
  public let modifiedAt: Date
}

extension QuickOpenNote {
  /// Every note that isn't in the trash.
  public static var untrashed: Select<QuickOpenNote, Note, ()> {
    Note
      .where { !$0.isTrashed }
      .select {
        QuickOpenNote.Columns(id: $0.id, folderID: $0.folderID, title: $0.title, modifiedAt: $0.modifiedAt)
      }
  }
}

public enum FuzzyMatch {
  public struct Match: Equatable, Sendable {
    /// Higher is better.
    public let score: Int
    /// Offsets of the matched characters in the text, counted in `Character`s.
    public let positions: [Int]
  }

  // Scoring weights.
  private static let matchScore = 16
  private static let wordStartBonus = 24
  private static let consecutiveBonus = 20
  private static let gapPenalty = 2
  private static let leadingPenalty = 1
  private static let maxLeadingPenalty = 10

  /// Matches `query` against `text`, ignoring case, diacritics and spaces in the query.
  /// Returns `nil` unless every query character appears in `text`, in order.
  public static func match(_ query: String, in text: String) -> Match? {
    let q = folded(query.filter { !$0.isWhitespace })
    guard !q.isEmpty else { return Match(score: 0, positions: []) }
    let original = Array(text)
    let t = folded(text, characters: original)
    let n = t.count
    let m = q.count
    guard m <= n, isSubsequence(q, of: t) else { return nil }

    let wordStart = (0..<n).map { j in
      j == 0
        || !(original[j - 1].isLetter || original[j - 1].isNumber)
        || (original[j - 1].isLowercase && original[j].isUppercase)
    }

    // best[i][j]: the best score matching q[0...i] with q[i] at t[j]; parent[i][j]: where
    // q[i-1] was. Non-consecutive steps lose `gapPenalty` per skipped character, so the best
    // earlier position is tracked as a running maximum of best[i-1][k] + gapPenalty * k.
    let none = Int.min / 2
    var best = Array(repeating: Array(repeating: none, count: n), count: m)
    var parent = Array(repeating: Array(repeating: -1, count: n), count: m)

    for j in 0..<n where t[j] == q[0] {
      best[0][j] = matchScore + (wordStart[j] ? wordStartBonus : 0) - min(j * leadingPenalty, maxLeadingPenalty)
    }
    for i in 1..<m {
      var runningMax = none
      var runningArg = -1
      for j in 1..<n {
        // Allow k <= j - 2 as a gapped predecessor.
        let k = j - 2
        if k >= 0, best[i - 1][k] > none {
          let value = best[i - 1][k] + gapPenalty * k
          if value > runningMax {
            runningMax = value
            runningArg = k
          }
        }
        guard t[j] == q[i] else { continue }
        let bonus = matchScore + (wordStart[j] ? wordStartBonus : 0)
        var score = none
        if best[i - 1][j - 1] > none {
          score = best[i - 1][j - 1] + bonus + consecutiveBonus
          parent[i][j] = j - 1
        }
        if runningArg >= 0 {
          let gapped = runningMax - gapPenalty * (j - 1) + bonus
          if gapped > score {
            score = gapped
            parent[i][j] = runningArg
          }
        }
        best[i][j] = score
      }
    }

    guard let end = (0..<n).max(by: { best[m - 1][$0] < best[m - 1][$1] }), best[m - 1][end] > none else {
      return nil
    }
    var positions = [end]
    var i = m - 1
    var j = end
    while i > 0 {
      j = parent[i][j]
      i -= 1
      positions.append(j)
    }
    return Match(score: best[m - 1][end], positions: positions.reversed())
  }

  /// The text's characters with case and diacritics removed, one per original character.
  /// Folding the whole string is much faster than folding each character; it falls back to
  /// per-character folding in the rare case folding changes the number of characters.
  private static func folded(_ text: String, characters: [Character]? = nil) -> [Character] {
    let characters = characters ?? Array(text)
    let whole = Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
    return whole.count == characters.count ? whole : characters.map(fold)
  }

  private static func fold(_ c: Character) -> Character {
    let folded = String(c).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    return folded.count == 1 ? folded.first! : c
  }

  private static func isSubsequence(_ q: [Character], of t: [Character]) -> Bool {
    var index = 0
    for c in t where c == q[index] {
      index += 1
      if index == q.count { return true }
    }
    return false
  }
}

public enum QuickOpen {
  /// A note matching the query, with the title characters to highlight.
  public struct Result: Identifiable, Sendable {
    public let store: StoreKind
    public let note: QuickOpenNote
    public let positions: [Int]
    public var id: SearchHit.ID { SearchHit.ID(store: store, noteID: note.id) }
  }

  /// Notes from both stores whose titles match `query`, best first; ties go to the most
  /// recently modified. With an empty query, the most recently modified notes.
  public static func rank(_ query: String, notes: [(StoreKind, QuickOpenNote)], limit: Int = 50) -> [Result] {
    let trimmed = query.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else {
      return notes
        .sorted { $0.1.modifiedAt > $1.1.modifiedAt }
        .prefix(limit)
        .map { Result(store: $0.0, note: $0.1, positions: []) }
    }
    return notes
      .compactMap { store, note in
        FuzzyMatch.match(trimmed, in: note.title).map { (store, note, $0) }
      }
      .sorted { a, b in
        a.2.score != b.2.score ? a.2.score > b.2.score : a.1.modifiedAt > b.1.modifiedAt
      }
      .prefix(limit)
      .map { Result(store: $0.0, note: $0.1, positions: $0.2.positions) }
  }

  /// Each folder's path from its store's top level ("Personal › Recipes"), by folder ID.
  public static func folderPaths(_ folders: [Folder]) -> [Folder.ID: String] {
    let byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var paths: [Folder.ID: String] = [:]
    for folder in folders {
      var names: [String] = []
      var current: Folder? = folder
      var visited: Set<Folder.ID> = []
      while let f = current, visited.insert(f.id).inserted {
        names.insert(f.name, at: 0)
        current = f.parentID.flatMap { byID[$0] }
      }
      paths[folder.id] = names.joined(separator: " › ")
    }
    return paths
  }
}
