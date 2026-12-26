import Testing

@testable import BreveCore

@Suite struct CommandPaletteTests {
  let commands = [
    PaletteCommand(title: "New Note", menu: ["File"], shortcut: "⌘N"),
    PaletteCommand(title: "Export All Notes…", menu: ["File"]),
    PaletteCommand(title: "Insert Row Below", menu: ["Table"]),
    PaletteCommand(title: "Insert Row Above", menu: ["Table"]),
    PaletteCommand(title: "Left", menu: ["Table", "Align Column"]),
    PaletteCommand(title: "Add Tag…", menu: ["Note"], shortcut: "⌃⌘T"),
  ]

  func titles(_ query: String, recents: [String] = []) -> [String] {
    CommandPalette.rank(query, commands: commands, recents: recents).map(\.command.title)
  }

  @Test func idIsTheMenuPath() {
    #expect(commands[4].id == "Table › Align Column › Left")
  }

  @Test func emptyQueryListsRecentsFirstThenMenuOrder() {
    #expect(titles("") == commands.map(\.title))
    #expect(titles("", recents: ["Note › Add Tag…", "Table › Insert Row Above", "Gone › Old"])
      == ["Add Tag…", "Insert Row Above", "New Note", "Export All Notes…", "Insert Row Below", "Left"])
  }

  @Test func matchesTitlesBeforePaths() {
    #expect(titles("row b").first == "Insert Row Below")
    // "align left" only matches through the menu path, and highlights nothing.
    let results = CommandPalette.rank("align left", commands: commands)
    #expect(results.map(\.command.title) == ["Left"])
    #expect(results[0].positions.isEmpty)
    #expect(titles("zzz").isEmpty)
  }

  @Test func recentsWinTies() {
    #expect(titles("insert row").prefix(2) == ["Insert Row Below", "Insert Row Above"])
    #expect(titles("insert row", recents: ["Table › Insert Row Above"]).prefix(2) == ["Insert Row Above", "Insert Row Below"])
  }

  @Test func notingKeepsTheNewestFew() {
    var recents: [String] = []
    for n in 0..<10 { recents = CommandPalette.noting("c\(n)", in: recents) }
    recents = CommandPalette.noting("c5", in: recents)
    #expect(recents == ["c5", "c9", "c8", "c7", "c6", "c4", "c3", "c2"])
  }
}
