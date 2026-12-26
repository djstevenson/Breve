import Foundation

// The command palette (⇧⌘P): run a menu command by typing part of its name. The app reads the
// commands from its menu bar; this ranks them.

/// A menu command as the palette lists it.
public struct PaletteCommand: Hashable, Identifiable, Sendable {
  /// The full path, e.g. "Table › Insert Row Below"; stable enough to remember recents by.
  public var id: String { (menu + [title]).joined(separator: " › ") }
  public var title: String
  /// The menus leading to it, e.g. ["Table"] or ["Table", "Align Column"].
  public var menu: [String]
  /// The keyboard shortcut as shown in menus (e.g. "⇧⌘F"), or "".
  public var shortcut: String

  public init(title: String, menu: [String], shortcut: String = "") {
    self.title = title
    self.menu = menu
    self.shortcut = shortcut
  }
}

public enum CommandPalette {
  public struct Result: Hashable, Identifiable, Sendable {
    public let command: PaletteCommand
    /// Matched character offsets in the title, shown in bold (empty when the match was on
    /// the menu path).
    public let positions: [Int]
    public var id: String { command.id }
  }

  /// How many recently run commands are remembered.
  public static let recentLimit = 8
  /// A match on the menu path ranks below a similar match on the title.
  private static let pathPenalty = 40

  /// Commands matching `query`, best first. Ties go to recently run commands, then menu
  /// order. With an empty query: recent commands, then the rest in menu order.
  public static func rank(_ query: String, commands: [PaletteCommand], recents: [String] = []) -> [Result] {
    let recentRank = Dictionary(recents.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    let unranked = recents.count
    let trimmed = query.trimmingCharacters(in: .whitespaces)

    guard !trimmed.isEmpty else {
      return commands.enumerated()
        .sorted { a, b in
          let (ra, rb) = (recentRank[a.element.id] ?? unranked, recentRank[b.element.id] ?? unranked)
          return ra != rb ? ra < rb : a.offset < b.offset
        }
        .map { Result(command: $0.element, positions: []) }
    }

    let scored = commands.enumerated().compactMap { offset, command -> (Int, Int, Result)? in
      if let match = FuzzyMatch.match(trimmed, in: command.title) {
        return (match.score, offset, Result(command: command, positions: match.positions))
      }
      if let match = FuzzyMatch.match(trimmed, in: command.id) {
        return (match.score - pathPenalty, offset, Result(command: command, positions: []))
      }
      return nil
    }
    return scored
      .sorted { a, b in
        if a.0 != b.0 { return a.0 > b.0 }
        let (ra, rb) = (recentRank[a.2.id] ?? unranked, recentRank[b.2.id] ?? unranked)
        return ra != rb ? ra < rb : a.1 < b.1
      }
      .map(\.2)
  }

  /// `recents` with `id` moved to the front, keeping at most `recentLimit`.
  public static func noting(_ id: String, in recents: [String]) -> [String] {
    Array(([id] + recents.filter { $0 != id }).prefix(recentLimit))
  }
}
