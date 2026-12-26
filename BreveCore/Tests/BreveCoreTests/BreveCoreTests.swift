import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing

@testable import BreveCore

/// A fresh, migrated in-memory database with triggers installed.
func makeDatabase() throws -> any DatabaseWriter {
  try openBreveDatabase(at: nil)
}

@Suite struct DatabaseSetupTests {
  @Test func migrationsCreateAllTables() throws {
    let database = try makeDatabase()
    let tables = try database.read { db in
      try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
    }
    for table in ["folders", "notes", "noteRevisions", "tags", "noteTags", "attachments", "noteTexts"] {
      #expect(tables.contains(table), "missing table \(table)")
    }
  }

  @Test func migratingTwiceIsHarmless() throws {
    let database = try makeDatabase()
    try DatabaseMigrator.breve.migrate(database)
  }

  @Test func storesAreSeparateDatabases() throws {
    let databases = try BreveDatabases.inMemory()
    try databases[.iCloud].write { db in _ = try Note.create(in: nil, body: "Synced", db: db) }
    let localCount = try databases[.local].read { db in try Note.all.fetchCount(db) }
    #expect(localCount == 0)
  }
}

@Suite struct NoteTitleTests {
  @Test(arguments: [
    ("", ""),
    ("   \n\n  ", ""),
    ("Hello", "Hello"),
    ("# Heading", "Heading"),
    ("###   Spaced heading  ", "Spaced heading"),
    ("\n\n  First real line\nSecond", "First real line"),
    ("#\n## \nActual title", "Actual title"),
    ("#hashtag is not a heading", "#hashtag is not a heading"),
    ("####### seven hashes", "####### seven hashes"),
    ("**Bold title**\nBody", "Bold title"),
    ("***Bold italic***", "Bold italic"),
    ("# *Emphasised heading*", "Emphasised heading"),
    ("**Bold** then plain", "**Bold** then plain"),
    ("**a** and **b**", "**a** and **b**"),
    ("\\# Escaped hash", "# Escaped hash"),
    ("1\\. Not a list", "1. Not a list"),
    ("\\*not emphasis\\*", "*not emphasis*"),
  ])
  func derivesTitle(body: String, expected: String) {
    #expect(deriveTitle(from: body) == expected)
  }

  @Test func capsLength() {
    let title = deriveTitle(from: String(repeating: "x", count: 500))
    #expect(title.count == maximumTitleLength)
  }
}

@Suite struct NoteOperationsTests {
  @Test func createAndUpdateDeriveTitle() throws {
    let database = try makeDatabase()
    let start = Date(timeIntervalSince1970: 1_000)
    let later = Date(timeIntervalSince1970: 2_000)
    let note = try database.write { db in try Note.create(in: nil, body: "# First", now: start, db: db) }
    #expect(note.title == "First")

    try database.write { db in try Note.updateBody(note.id, to: "# Second\nbody", now: later, db: db) }
    let saved = try #require(try database.read { db in try Note.find(note.id).fetchOne(db) })
    #expect(saved.title == "Second")
    #expect(saved.body == "# Second\nbody")
    #expect(saved.modifiedAt == later)
  }

  @Test func unchangedBodyDoesNotBumpModifiedAt() throws {
    let database = try makeDatabase()
    let start = Date(timeIntervalSince1970: 1_000)
    let note = try database.write { db in try Note.create(in: nil, body: "Same", now: start, db: db) }
    try database.write { db in
      try Note.updateBody(note.id, to: "Same", now: Date(timeIntervalSince1970: 9_000), db: db)
    }
    let saved = try #require(try database.read { db in try Note.find(note.id).fetchOne(db) })
    #expect(saved.modifiedAt == start)
  }

  @Test func folderCannotMoveIntoItsOwnDescendant() throws {
    let database = try makeDatabase()
    try database.write { db in
      let parent = try Folder.create(named: "Parent", in: nil, db: db)
      let child = try Folder.create(named: "Child", in: parent.id, db: db)
      let grandchild = try Folder.create(named: "Grandchild", in: child.id, db: db)
      #expect(throws: BreveError.folderMoveWouldCreateCycle) {
        try Folder.move(parent.id, to: grandchild.id, db: db)
      }
      #expect(throws: BreveError.folderMoveWouldCreateCycle) {
        try Folder.move(parent.id, to: parent.id, db: db)
      }
      try Folder.move(grandchild.id, to: nil, db: db)
    }
  }

  @Test func trashingFolderTrashesNotesInsideAndDeletesSubfolders() throws {
    let database = try makeDatabase()
    try database.write { db in
      let work = try Folder.create(named: "Work", in: nil, db: db)
      let projects = try Folder.create(named: "Projects", in: work.id, db: db)
      let keep = try Folder.create(named: "Keep", in: nil, db: db)
      let inWork = try Note.create(in: work.id, body: "A", db: db)
      let inProjects = try Note.create(in: projects.id, body: "B", db: db)
      let inKeep = try Note.create(in: keep.id, body: "C", db: db)

      try Folder.trash(work.id, db: db)

      #expect(try Folder.all.fetchAll(db).map(\.id) == [keep.id])
      // Notes survive (trashed, moved to top level), so they can be restored.
      let trashed = try Note.where(\.isTrashed).fetchAll(db)
      #expect(Set(trashed.map(\.id)) == [inWork.id, inProjects.id])
      #expect(trashed.allSatisfy { $0.folderID == nil })
      #expect(try Note.find(inKeep.id).fetchOne(db)?.isTrashed == false)
    }
  }
}

@Suite struct RevisionTests {
  @Test func recordsOnlyWhenBodyChanged() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "v1", db: db)
      #expect(try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "Mac", now: .init(timeIntervalSince1970: 1), db: db))
      #expect(try !NoteRevision.recordIfChanged(noteID: note.id, deviceName: "Mac", now: .init(timeIntervalSince1970: 2), db: db))

      try Note.updateBody(note.id, to: "v2", db: db)
      #expect(try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "Mac", now: .init(timeIntervalSince1970: 3), db: db))

      let bodies = try NoteRevision.order(by: \.createdAt).select(\.body).fetchAll(db)
      #expect(bodies == ["v1", "v2"])
    }
  }

  @Test func revisionsAreDeletedWithTheirNote() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "v1", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "Mac", db: db)
      try Note.find(note.id).delete().execute(db)
      #expect(try NoteRevision.all.fetchCount(db) == 0)
    }
  }
}

@Suite struct FolderTreeTests {
  @Test func sortsFoldersThenNotesNaturally() {
    let root = Folder(id: UUID(), name: "Root")
    let folders = [
      Folder(id: UUID(), name: "folder 10"),
      root,
      Folder(id: UUID(), name: "folder 2"),
    ]
    let notes = [
      NoteSummary(id: UUID(), folderID: nil, title: "zebra"),
      NoteSummary(id: UUID(), folderID: nil, title: "Apple"),
      NoteSummary(id: UUID(), folderID: root.id, title: "inside"),
    ]
    let tree = buildTree(folders: folders, notes: notes)
    #expect(tree.map(\.label) == ["folder 2", "folder 10", "Root", "Apple", "zebra"])
    #expect(tree[2].children?.map(\.label) == ["inside"])
    #expect(tree[0].children == [], "empty folders still have a (empty) children array")
    #expect(tree[3].children == nil)
  }

  @Test func orphansAppearAtTopLevel() {
    let missingParent = UUID()
    let tree = buildTree(
      folders: [Folder(id: UUID(), parentID: missingParent, name: "Orphan folder")],
      notes: [NoteSummary(id: UUID(), folderID: missingParent, title: "Orphan note")]
    )
    #expect(tree.map(\.label) == ["Orphan folder", "Orphan note"])
  }

  @Test func cyclesDoNotRecurseForever() {
    let a = UUID()
    let b = UUID()
    let tree = buildTree(
      folders: [Folder(id: a, parentID: b, name: "A"), Folder(id: b, parentID: a, name: "B")],
      notes: []
    )
    // Neither folder is reachable from the top level, so the tree is empty, but it terminates.
    #expect(tree.isEmpty)
  }

  @Test func summariesQueryExcludesTrash() throws {
    let database = try makeDatabase()
    let summaries = try database.write { db in
      try Note.create(in: nil, body: "Keep", db: db)
      let gone = try Note.create(in: nil, body: "Gone", db: db)
      try Note.trash(gone.id, db: db)
      return try NoteSummary.untrashed.fetchAll(db)
    }
    #expect(summaries.map(\.title) == ["Keep"])
  }
}

@Suite struct SearchTests {
  @Test(arguments: [
    ("", nil),
    ("   ", nil),
    ("mark", #""mark"*"#),
    ("hello wor", #""hello" "wor"*"#),
    (#"say "hi""#, #""say" """hi"""*"#),
    ("NOT -x a:b", #""NOT" "-x" "a:b"*"#),
  ] as [(String, String?)])
  func buildsSafeQueries(input: String, expected: String?) {
    #expect(Search.ftsQuery(from: input) == expected)
  }

  @Test func indexFollowsInsertUpdateAndDelete() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# Groceries\nbuy apples", db: db)
      #expect(try Search.plain("apples", store: .iCloud, db: db).map(\.noteID) == [note.id])

      try Note.updateBody(note.id, to: "# Groceries\nbuy pears", db: db)
      #expect(try Search.plain("apples", store: .iCloud, db: db).isEmpty)
      #expect(try Search.plain("pears", store: .iCloud, db: db).count == 1)

      try Note.find(note.id).delete().execute(db)
      #expect(try Search.plain("pears", store: .iCloud, db: db).isEmpty)
    }
  }

  @Test func matchesPrefixesAndIgnoresDiacritics() throws {
    let database = try makeDatabase()
    try database.write { db in
      try Note.create(in: nil, body: "Notes about Markdown at the café", db: db)
      #expect(try Search.plain("mark", store: .iCloud, db: db).count == 1)
      #expect(try Search.plain("cafe", store: .iCloud, db: db).count == 1)
      #expect(try Search.plain("CAFÉ", store: .iCloud, db: db).count == 1)
      #expect(try Search.plain("markdown missing", store: .iCloud, db: db).isEmpty)
    }
  }

  @Test func excludesTrashAndHighlightsSnippets() throws {
    let database = try makeDatabase()
    try database.write { db in
      let trashed = try Note.create(in: nil, body: "secret plans", db: db)
      try Note.trash(trashed.id, db: db)
      try Note.create(in: nil, body: "Title\nthe plans are here", db: db)

      let hits = try Search.plain("plans", store: .iCloud, db: db)
      #expect(hits.count == 1)
      #expect(hits[0].title == "Title")
      #expect(hits[0].snippet.contains("\(Search.highlightStart)plans\(Search.highlightEnd)"))
    }
  }

  @Test func searchesBothStores() async throws {
    let databases = try BreveDatabases.inMemory()
    try await databases.synced.write { db in _ = try Note.create(in: nil, body: "shared idea", db: db) }
    try await databases.local.write { db in _ = try Note.create(in: nil, body: "private idea", db: db) }

    let hits = try await Search.plain("idea", in: databases)
    #expect(Set(hits.map(\.store)) == [.iCloud, .local])
  }
}

extension TreeNode {
  /// The folder name or note title, for readable assertions.
  var label: String {
    switch self {
    case .folder(let folder, _): folder.name
    case .note(let note): note.title
    }
  }
}

@Suite struct LineSearchTests {
  func search(_ text: String, _ kind: LineQuery.Kind = .exact, matchCase: Bool = false, in database: any DatabaseWriter) throws -> [NoteMatches] {
    try database.read { db in
      try Search.lines(LineQuery(text, kind: kind, matchCase: matchCase), store: .iCloud, db: db)
    }
  }

  @Test func findsSubstringsInsideWords() throws {
    let database = try makeDatabase()
    try database.write { db in _ = try Note.create(in: nil, body: "# Typos\n\nA blockqote here", db: db) }
    let results = try search("qote", in: database)
    #expect(results.count == 1)
    #expect(results.first?.lines.map(\.line) == [3])
    #expect(results.first?.lines.first?.markedText == "A block\u{2}qote\u{3} here")
  }

  @Test func shortQueriesScanEveryNote() throws {
    let database = try makeDatabase()
    try database.write { db in
      _ = try Note.create(in: nil, body: "x = 1\ny = 2", db: db)
      _ = try Note.create(in: nil, body: "nothing", db: db)
    }
    #expect(try search("y ", in: database).first?.lines.map(\.line) == [2])
    #expect(try search("q", in: database).isEmpty)
  }

  @Test func matchCase() throws {
    let database = try makeDatabase()
    try database.write { db in _ = try Note.create(in: nil, body: "Swift\nswift", db: db) }
    #expect(try search("swift", in: database).first?.totalLineCount == 2)
    #expect(try search("swift", matchCase: true, in: database).first?.lines.map(\.line) == [2])
    #expect(try search("SWIFT", matchCase: true, in: database).isEmpty)
  }

  @Test func offsetsAreUTF16AndLinesFollowTheEditor() throws {
    let database = try makeDatabase()
    try database.write { db in _ = try Note.create(in: nil, body: "one\r\n👍 two\rthree\n  four two", db: db) }
    let lines = try #require(try search("two", in: database).first).lines
    #expect(lines.map(\.line) == [2, 4])
    #expect(lines[0].firstMatch == 3..<6)  // 👍 is two UTF-16 units, then a space
    #expect(lines[1].firstMatch == 7..<10)
    #expect(lines[1].text == "four two")  // leading whitespace removed
    #expect(lines[1].ranges == [5..<8])
  }

  @Test func regexAnchorsMatchLines() throws {
    let database = try makeDatabase()
    try database.write { db in _ = try Note.create(in: nil, body: "# A\ntext # not\n## B", db: db) }
    #expect(try search("^#+ ", .regex, in: database).first?.lines.map(\.line) == [1, 3])
  }

  @Test func invalidRegexThrows() throws {
    let database = try makeDatabase()
    #expect(throws: SearchError.self) { try search("(", .regex, in: database) }
  }

  @Test func trigramIndexFollowsInsertUpdateAndDelete() throws {
    let database = try makeDatabase()
    let note = try database.write { db in try Note.create(in: nil, body: "alpha", db: db) }
    #expect(try search("lph", in: database).count == 1)
    try database.write { db in try Note.updateBody(note.id, to: "beta", db: db) }
    #expect(try search("lph", in: database).isEmpty)
    #expect(try search("eta", in: database).count == 1)
    try database.write { db in try Note.delete(note).execute(db) }
    #expect(try search("eta", in: database).isEmpty)
  }

  @Test func migrationIndexesExistingNotes() throws {
    // Migrate up to just before the trigram index, add a note, then finish migrating.
    let database = try DatabaseQueue()
    try DatabaseMigrator.breve.migrate(database, upTo: "Create foreign key indexes")
    try database.write { db in
      try db.execute(sql: "INSERT INTO notes (id, title, body) VALUES ('00000000-0000-0000-0000-000000000001', 'Old', 'an old blockqote')")
    }
    try DatabaseMigrator.breve.migrate(database)
    #expect(try search("qote", in: database).count == 1)
  }

  @Test func excludesTrashAndSortsNewestFirst() throws {
    let database = try makeDatabase()
    let (older, newer) = try database.write { db in
      let older = try Note.create(in: nil, body: "match", now: Date(timeIntervalSince1970: 1), db: db)
      let newer = try Note.create(in: nil, body: "match", now: Date(timeIntervalSince1970: 2), db: db)
      let trashed = try Note.create(in: nil, body: "match", now: Date(timeIntervalSince1970: 3), db: db)
      try Note.trash(trashed.id, db: db)
      return (older, newer)
    }
    #expect(try search("match", in: database).map(\.noteID) == [newer.id, older.id])
  }

  @Test func searchesBothStores() async throws {
    let databases = try BreveDatabases.inMemory()
    try await databases.synced.write { db in _ = try Note.create(in: nil, body: "shared text", db: db) }
    try await databases.local.write { db in _ = try Note.create(in: nil, body: "more shared", db: db) }
    let results = try await Search.lines(LineQuery("shared", kind: .exact), in: databases)
    #expect(Set(results.map(\.store)) == [.iCloud, .local])
  }
}

@Suite struct ImportTests {
  let created = Date(timeIntervalSince1970: 1_000_000)
  let modified = Date(timeIntervalSince1970: 2_000_000)

  var sample: ImportFolder {
    ImportFolder(
      name: "ignored",
      folders: [
        ImportFolder(
          name: "Recipes",
          folders: [ImportFolder(name: "Baking", notes: [note("# Bread")])],
          notes: [note("Soup\nwith leeks")]
        )
      ],
      notes: [note("Top level")]
    )
  }

  func note(_ markdown: String) -> ImportedNote {
    ImportedNote(markdown: markdown, createdAt: created, modifiedAt: modified)
  }

  @Test func writesTheTreeWithDatesAndRevisions() throws {
    let database = try makeDatabase()
    let result = try database.write { db in
      try Import.write(sample, named: "Apple Notes", deviceName: "Apple Notes import", db: db)
    }
    #expect(result.folderName == "Apple Notes")
    #expect(result.noteCount == 3)
    #expect(sample.totalNoteCount == 3)

    try database.read { db in
      let folders = try Folder.all.fetchAll(db)
      let notes = try Note.all.fetchAll(db)
      let tree = buildTree(folders: folders, notes: try NoteSummary.untrashed.fetchAll(db))
      #expect(tree.count == 1)
      guard case .folder(let top, let children) = try #require(tree.first) else {
        Issue.record("expected a folder")
        return
      }
      #expect(top.id == result.folderID)
      #expect(children.count == 2)  // Recipes, then "Top level"

      let bread = try #require(notes.first { $0.title == "Bread" })
      #expect(bread.createdAt == created)
      #expect(bread.modifiedAt == modified)
      let baking = try #require(folders.first { $0.name == "Baking" })
      #expect(bread.folderID == baking.id)

      let revisions = try NoteRevision.all.fetchAll(db)
      #expect(revisions.count == 3)
      #expect(revisions.allSatisfy { $0.deviceName == "Apple Notes import" && $0.createdAt == modified })
    }
  }

  @Test func avoidsReusingATopLevelFolderName() throws {
    let database = try makeDatabase()
    let names = try database.write { db in
      try Folder.create(named: "Apple Notes", in: nil, db: db)
      let second = try Import.write(sample, named: "Apple Notes", deviceName: "x", db: db)
      let third = try Import.write(sample, named: "Apple Notes", deviceName: "x", db: db)
      return [second.folderName, third.folderName]
    }
    #expect(names == ["Apple Notes 2", "Apple Notes 3"])
  }

  @Test func importedNotesAreSearchable() throws {
    let database = try makeDatabase()
    try database.write { db in _ = try Import.write(sample, named: "Apple Notes", deviceName: "x", db: db) }
    let hits = try database.read { db in try Search.plain("leeks", store: .iCloud, db: db) }
    #expect(hits.map(\.title) == ["Soup"])
  }
}

@Suite struct TagTests {
  @Test(arguments: [
    ("recipes", "recipes"),
    ("  #Tax  ", "Tax"),
    ("##two  words\there", "two words here"),
    ("#", nil),
    ("   ", nil),
  ] as [(String, String?)])
  func normalizesNames(input: String, expected: String?) {
    #expect(Tag.normalizedName(input) == expected)
  }

  @Test func addingIgnoresCaseAndIsIdempotent() throws {
    let database = try makeDatabase()
    let names = try database.write { db in
      let note = try Note.create(in: nil, body: "n", db: db)
      try Note.addTag(named: "Recipes", to: note.id, db: db)
      try Note.addTag(named: "recipes", to: note.id, db: db)
      try Note.addTag(named: "#tax", to: note.id, db: db)
      #expect(try Tag.all.fetchCount(db) == 2)
      #expect(try NoteTag.all.fetchCount(db) == 2)
      return try Note.tagNames(of: note.id, db: db)
    }
    #expect(names == ["Recipes", "tax"])
  }

  @Test func sharedTagIsReusedAcrossNotes() throws {
    let database = try makeDatabase()
    try database.write { db in
      let a = try Note.create(in: nil, body: "a", db: db)
      let b = try Note.create(in: nil, body: "b", db: db)
      try Note.addTag(named: "work", to: a.id, db: db)
      try Note.addTag(named: "Work", to: b.id, db: db)
      #expect(try Tag.all.fetchCount(db) == 1)
    }
  }

  @Test func removingUnlinksButKeepsTheTag() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "n", db: db)
      try Note.addTag(named: "travel", to: note.id, db: db)
      try Note.removeTag(named: "TRAVEL", from: note.id, db: db)
      #expect(try Note.tagNames(of: note.id, db: db).isEmpty)
      #expect(try Tag.all.fetchCount(db) == 1)
    }
  }

  @Test func renameMergesIntoAnExistingTag() throws {
    let database = try makeDatabase()
    try database.write { db in
      let a = try Note.create(in: nil, body: "a", db: db)
      let b = try Note.create(in: nil, body: "b", db: db)
      try Note.addTag(named: "food", to: a.id, db: db)
      try Note.addTag(named: "recipes", to: a.id, db: db)
      try Note.addTag(named: "food", to: b.id, db: db)
      try Tag.rename("food", to: "Recipes", db: db)
      #expect(try Tag.all.fetchAll(db).map(\.name) == ["Recipes"])
      #expect(try Note.tagNames(of: a.id, db: db) == ["Recipes"])
      #expect(try Note.tagNames(of: b.id, db: db) == ["Recipes"])
      #expect(try NoteTag.all.fetchCount(db) == 2)  // a's duplicate link was dropped
    }
  }

  @Test func renameChangesCase() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "n", db: db)
      try Note.addTag(named: "ideas", to: note.id, db: db)
      try Tag.rename("ideas", to: "Ideas", db: db)
      #expect(try Note.tagNames(of: note.id, db: db) == ["Ideas"])
    }
  }

  @Test func deleteKeepsNotes() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "n", db: db)
      try Note.addTag(named: "old", to: note.id, db: db)
      try Tag.delete(named: "OLD", db: db)
      #expect(try Tag.all.fetchCount(db) == 0)
      #expect(try NoteTag.all.fetchCount(db) == 0)
      #expect(try Note.all.fetchCount(db) == 1)
    }
  }

  @Test func usesExcludeTrashedNotes() throws {
    let database = try makeDatabase()
    let uses = try database.write { db in
      let kept = try Note.create(in: nil, body: "Kept", db: db)
      let trashed = try Note.create(in: nil, body: "Trashed", db: db)
      try Note.addTag(named: "x", to: kept.id, db: db)
      try Note.addTag(named: "x", to: trashed.id, db: db)
      try Note.trash(trashed.id, db: db)
      return try TagUse.untrashed.fetchAll(db)
    }
    #expect(uses.map(\.title) == ["Kept"])
  }

  @Test func mergesAcrossStores() async throws {
    let databases = try BreveDatabases.inMemory()
    try await databases.synced.write { db in
      let a = try Note.create(in: nil, body: "Beta", db: db)
      let b = try Note.create(in: nil, body: "Alpha", db: db)
      try Note.addTag(named: "work", to: a.id, db: db)
      try Note.addTag(named: "work", to: b.id, db: db)
      _ = try Tag.insert { Tag(id: UUID(), name: "unused") }.execute(db)
    }
    try await databases.local.write { db in
      let c = try Note.create(in: nil, body: "Gamma", db: db)
      try Note.addTag(named: "Work", to: c.id, db: db)
    }
    var names: [String] = []
    var uses: [(StoreKind, TagUse)] = []
    for store in StoreKind.allCases {
      let (storeNames, storeUses) = try await databases[store].read { db in
        (try Tag.all.fetchAll(db).map(\.name), try TagUse.untrashed.fetchAll(db))
      }
      names += storeNames
      uses += storeUses.map { (store, $0) }
    }
    let merged = Tags.merge(names: names, uses: uses)
    #expect(merged.map(\.name) == ["unused", "work"])  // "work" is used on more notes than "Work"
    #expect(merged[0].notes.isEmpty)
    #expect(merged[1].notes.map(\.summary.title) == ["Alpha", "Beta", "Gamma"])
    #expect(Set(merged[1].notes.map(\.store)) == [.iCloud, .local])
  }
}

@Suite struct SaveEditTests {
  @Test func unchangedNoteJustSaves() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# A", db: db)
      let changed = try Note.saveEdit(note.id, text: "# A\nmore", base: "# A", replacedChangeName: "Elsewhere", db: db)
      #expect(!changed)
      #expect(try Note.find(note.id).fetchOne(db)?.body == "# A\nmore")
      #expect(try NoteRevision.all.fetchAll(db).isEmpty)
    }
  }

  @Test func changeFromElsewhereIsKeptAsRevision() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# A", db: db)
      // Synced from the other Mac while this one was editing from "# A".
      try Note.updateBody(note.id, to: "# A\nfrom the other Mac", db: db)
      let changed = try Note.saveEdit(note.id, text: "# A\nfrom here", base: "# A", replacedChangeName: "Elsewhere", db: db)
      #expect(changed)
      #expect(try Note.find(note.id).fetchOne(db)?.body == "# A\nfrom here")
      let revisions = try NoteRevision.all.fetchAll(db)
      #expect(revisions.map(\.body) == ["# A\nfrom the other Mac"])
      #expect(revisions.map(\.deviceName) == ["Elsewhere"])
    }
  }

  @Test func alreadyRecordedChangeIsNotDuplicated() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# A", db: db)
      try Note.updateBody(note.id, to: "# B", db: db)
      // The other Mac's own revision of "# B" synced too.
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "Other Mac", db: db)
      try Note.saveEdit(note.id, text: "# C", base: "# A", replacedChangeName: "Elsewhere", db: db)
      #expect(try NoteRevision.all.fetchAll(db).map(\.deviceName) == ["Other Mac"])
      #expect(try Note.find(note.id).fetchOne(db)?.body == "# C")
    }
  }

  @Test func sameTextFromElsewhereIsNotAConflict() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# A", db: db)
      try Note.updateBody(note.id, to: "# B", db: db)
      #expect(try !Note.saveEdit(note.id, text: "# B", base: "# A", replacedChangeName: "Elsewhere", db: db))
      #expect(try NoteRevision.all.fetchAll(db).isEmpty)
    }
  }
}

@Suite struct RevisionHistoryTests {
  let start = Date(timeIntervalSince1970: 1_800_000_000)

  @Test func historyIsNewestFirst() throws {
    let database = try makeDatabase()
    let history = try database.write { db in
      let note = try Note.create(in: nil, body: "one", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "A", now: start, db: db)
      try Note.updateBody(note.id, to: "two", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "B", now: start + 60, db: db)
      return try RevisionSummary.history(of: note.id).fetchAll(db)
    }
    #expect(history.map(\.deviceName) == ["B", "A"])
  }

  @Test func restoreRecordsCurrentThenRestoredText() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# Old", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "A", now: start, db: db)
      let old = try RevisionSummary.history(of: note.id).fetchAll(db)[0]
      try Note.updateBody(note.id, to: "# New", db: db)

      #expect(try Note.restore(toRevision: old.id, deviceName: "B", now: start + 60, db: db))
      let restored = try #require(try Note.find(note.id).fetchOne(db))
      #expect(restored.body == "# Old")
      #expect(restored.title == "Old")
      let bodies = try NoteRevision
        .where { $0.noteID.eq(note.id) }
        .order { $0.createdAt.desc() }
        .select(\.body)
        .fetchAll(db)
      #expect(bodies == ["# Old", "# New", "# Old"])
    }
  }

  @Test func restoreIsANoOpWhenTextMatches() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "same", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "A", now: start, db: db)
      let revision = try RevisionSummary.history(of: note.id).fetchAll(db)[0]
      #expect(try !Note.restore(toRevision: revision.id, deviceName: "A", db: db))
      #expect(try NoteRevision.all.fetchCount(db) == 1)
    }
  }

  @Test func createFromRevisionUsesSameFolder() throws {
    let database = try makeDatabase()
    try database.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "draft", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "A", now: start, db: db)
      try Note.updateBody(note.id, to: "final", db: db)
      let revision = try RevisionSummary.history(of: note.id).fetchAll(db)[0]

      let copy = try #require(try Note.createFromRevision(revision.id, deviceName: "A", db: db))
      #expect(copy.folderID == folder.id)
      #expect(copy.body == "draft")
      #expect(try RevisionSummary.history(of: copy.id).fetchAll(db).count == 1)
      #expect(try Note.find(note.id).select(\.body).fetchOne(db) == "final")
    }
  }

  @Test func trashedNotesKeepRevisions() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "x", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "A", db: db)
      try Note.trash(note.id, db: db)
      #expect(try RevisionSummary.history(of: note.id).fetchAll(db).count == 1)
    }
  }
}

@Suite struct QuickOpenTests {
  @Test func matchesSubsequenceIgnoringCaseAndDiacritics() throws {
    #expect(FuzzyMatch.match("mtgnts", in: "Meeting notes") != nil)
    #expect(FuzzyMatch.match("CAFE", in: "Café ideas") != nil)
    #expect(FuzzyMatch.match("meeting notes", in: "Meeting notes")?.positions.count == 12)
    #expect(FuzzyMatch.match("xyz", in: "Meeting notes") == nil)
    #expect(FuzzyMatch.match("seton", in: "notes") == nil)  // order matters
  }

  @Test func prefersWordStartsAndConsecutiveRuns() throws {
    let wordStarts = try #require(FuzzyMatch.match("mn", in: "Meeting notes"))
    #expect(wordStarts.positions == [0, 8])
    let prefix = try #require(FuzzyMatch.match("rec", in: "Recipes"))
    let scattered = try #require(FuzzyMatch.match("rec", in: "Rough ice cream"))
    #expect(prefix.score > scattered.score)
  }

  @Test func ranksBestFirstThenNewest() throws {
    let old = Date(timeIntervalSince1970: 0)
    let new = Date(timeIntervalSince1970: 1000)
    func note(_ title: String, _ date: Date) -> (StoreKind, QuickOpenNote) {
      (.iCloud, QuickOpenNote(id: UUID(), folderID: nil, title: title, modifiedAt: date))
    }
    let notes = [note("Tax return", old), note("Tax 2025", new), note("Shopping", new)]
    #expect(QuickOpen.rank("tax", notes: notes).map(\.note.title) == ["Tax 2025", "Tax return"])
    #expect(QuickOpen.rank("tr", notes: notes).first?.note.title == "Tax return")
    #expect(QuickOpen.rank("", notes: notes).first?.note.modifiedAt == new)
    #expect(QuickOpen.rank("", notes: notes, limit: 2).count == 2)
  }

  @Test func folderPathsWalkUpToTheTop() throws {
    let personal = Folder(id: UUID(), parentID: nil, name: "Personal")
    let recipes = Folder(id: UUID(), parentID: personal.id, name: "Recipes")
    let paths = QuickOpen.folderPaths([recipes, personal])
    #expect(paths[recipes.id] == "Personal › Recipes")
    #expect(paths[personal.id] == "Personal")
  }

  @Test func untrashedQueryExcludesTrash() throws {
    let database = try makeDatabase()
    let titles = try database.write { db in
      try Note.create(in: nil, body: "# Kept", db: db)
      let gone = try Note.create(in: nil, body: "# Gone", db: db)
      try Note.trash(gone.id, db: db)
      return try QuickOpenNote.untrashed.fetchAll(db).map(\.title)
    }
    #expect(titles == ["Kept"])
  }
}

@Suite struct SyncSafetyMigrationTests {
  /// SyncEngine refuses to start if any table references itself.
  @Test func noTableReferencesItself() throws {
    let database = try makeDatabase()
    let selfReferences = try database.read { db in
      try String.fetchAll(db, sql: """
        SELECT m.name FROM sqlite_master AS m, pragma_foreign_key_list(m.name) AS f
        WHERE m.type = 'table' AND f."table" = m.name
        """)
    }
    #expect(selfReferences.isEmpty)
  }

  @Test func deletingAFolderKeepsItsNotes() throws {
    let database = try makeDatabase()
    try database.write { db in
      let folder = try Folder.create(named: "Old", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "# Keep me", db: db)
      try Folder.find(folder.id).delete().execute(db)
      let kept = try #require(try Note.find(note.id).fetchOne(db))
      #expect(kept.folderID == nil)
      #expect(kept.body == "# Keep me")
    }
  }

  @Test func rebuildKeepsExistingData() throws {
    let database = try DatabaseQueue(configuration: {
      var configuration = Configuration()
      configuration.foreignKeysEnabled = true
      return configuration
    }())
    // A database as it was before the rebuild, with some data in it.
    try DatabaseMigrator.breve.migrate(database, upTo: "Create trigram index")
    // No triggers: today's need later tables. The search indexes are rebuilt by a later
    // migration ("Search index keys").
    let (folderID, noteID) = try database.write { db in
      // SQL rather than Folder.create: this schema predates later folder columns.
      let folder = (id: UUID(), name: "Recipes")
      try #sql("INSERT INTO \"folders\" (\"id\", \"name\") VALUES (\(bind: folder.id), \(bind: folder.name))").execute(db)
      let noteID = try insertOldNote(in: folder.id, body: "# Pancakes\n\nflour and eggs", db: db)
      try NoteRevision.recordIfChanged(noteID: noteID, deviceName: "A", db: db)
      try Note.addTag(named: "breakfast", to: noteID, db: db)
      return (folder.id, noteID)
    }

    try DatabaseMigrator.breve.migrate(database)
    // Temporary triggers referencing the old table are dropped with it; reinstall, as
    // `openBreveDatabase` does after migrating.
    try database.write { db in try installTriggers(db) }

    try database.write { db in
      let note = try #require(try Note.find(noteID).fetchOne(db))
      #expect(note.folderID == folderID)
      #expect(note.title == "Pancakes")
      #expect(try RevisionSummary.history(of: noteID).fetchAll(db).count == 1)
      #expect(try Note.tagNames(of: noteID, db: db) == ["breakfast"])
      #expect(try db.foreignKeyViolations().map { _ in 1 }.isEmpty)
      // Search still finds it, and the triggers still keep the indexes current.
      try Note.updateBody(noteID, to: "# Pancakes\n\nflour, eggs and buttermilk", db: db)
    }
    let words = try database.read { db in try Search.plain("buttermilk", store: .iCloud, db: db) }
    #expect(words.map(\.noteID) == [noteID])
  }
}

/// Inserts a note with SQL, using only the columns the first schema had, for tests that start
/// from an older database (`Note.create` writes every current column).
func insertOldNote(in folderID: Folder.ID?, body: String, db: Database) throws -> Note.ID {
  let id = UUID()
  let now = Date()
  try #sql(
    """
    INSERT INTO "notes" ("id", "title", "body", "createdAt", "modifiedAt")
    VALUES (\(bind: id), \(bind: deriveTitle(from: body)), \(bind: body), \(bind: now), \(bind: now))
    """
  )
  .execute(db)
  // Separately: `#sql` warns about binding an optional.
  if let folderID {
    try #sql(#"UPDATE "notes" SET "folderID" = \#(bind: folderID) WHERE "id" = \#(bind: id)"#).execute(db)
  }
  return id
}

@Suite struct BackupTests {
  @Test func copyContainsTheNotes() throws {
    let database = try makeDatabase()
    try database.write { db in _ = try Note.create(in: nil, body: "# Backed up", db: db) }
    let directory = URL.temporaryDirectory.appending(path: "BreveBackupTests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    let first = try Backup.copy(of: database, named: "synced", to: directory, now: now)
    let second = try Backup.copy(of: database, named: "synced", to: directory, now: now)
    #expect(first != second)  // same second: doesn't overwrite

    let copy = try DatabaseQueue(path: first.path(percentEncoded: false))
    let titles = try copy.read { db in try Note.all.fetchAll(db).map(\.title) }
    #expect(titles == ["Backed up"])
  }
}

@Suite struct MigrationBackupTests {
  @Test func backsUpAnExistingFileBeforeMigrating() throws {
    let directory = URL.temporaryDirectory.appending(path: "BreveMigrationBackup-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let backups = directory.appending(path: "Backups")
    let database = try DatabaseQueue(path: directory.appending(path: "synced.sqlite").path(percentEncoded: false))
    // An older database with a note in it.
    try DatabaseMigrator.breve.migrate(database, upTo: "Create trigram index")
    try database.write { db in _ = try insertOldNote(in: nil, body: "# Old", db: db) }

    try migrateBreveDatabase(database, backupName: "synced", backupDirectory: backups)
    let copies = try FileManager.default.contentsOfDirectory(atPath: backups.path(percentEncoded: false))
    #expect(copies.count == 1)
    #expect(copies.first?.hasPrefix("synced-before-update-") == true)

    // Migrating an up-to-date database makes no more copies.
    try migrateBreveDatabase(database, backupName: "synced", backupDirectory: backups)
    let after = try FileManager.default.contentsOfDirectory(atPath: backups.path(percentEncoded: false))
    #expect(after.count == 1)
  }
}

@Suite struct FirstSyncBackupTests {
  @Test func backsUpOnlyOnce() throws {
    let database = try makeDatabase()
    let directory = URL.temporaryDirectory.appending(path: "BreveFirstSync-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    try BreveSync.backUpBeforeFirstSync(database, to: directory)
    try BreveSync.backUpBeforeFirstSync(database, to: directory)
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
    #expect(files.count == 1)
    #expect(files.first?.hasPrefix("synced-before-sync-") == true)
  }
}

@Suite struct TransferTests {
  @Test func noteMovesWithRevisionsAndTags() throws {
    let source = try makeDatabase()
    let destination = try makeDatabase()
    let noteID = try source.write { db in
      let note = try Note.create(in: nil, body: "# Pancakes\n\nflour", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "A", db: db)
      try Note.addTag(named: "Breakfast", to: note.id, db: db)
      return note.id
    }
    // The destination already has the tag, in another case.
    let existingTag = try destination.write { db in
      let other = try Note.create(in: nil, body: "# Other", db: db)
      try Note.addTag(named: "breakfast", to: other.id, db: db)
      return try Tag.all.fetchOne(db)?.id
    }

    let moved = try Transfer.move(notes: [noteID], folders: [], from: source, to: destination, into: nil)

    #expect(moved.notes == [noteID])
    try destination.read { db throws in
      let note = try #require(try Note.find(noteID).fetchOne(db))
      #expect(note.title == "Pancakes")
      #expect(try RevisionSummary.history(of: noteID).fetchAll(db).count == 1)
      #expect(try Note.tagNames(of: noteID, db: db) == ["breakfast"])
      #expect(try Tag.all.fetchAll(db).map(\.id) == [existingTag])
    }
    // Search finds it in the destination, not the source.
    #expect(try destination.read { db in try Search.plain("flour", store: .local, db: db) }.count == 1)
    #expect(try source.read { db in try Search.plain("flour", store: .iCloud, db: db) }.isEmpty)
    try source.read { db throws in
      #expect(try Note.all.fetchAll(db).isEmpty)
      #expect(try NoteRevision.all.fetchAll(db).isEmpty)
      #expect(try NoteTag.all.fetchAll(db).isEmpty)
    }
  }

  @Test func folderMovesWithSubfoldersAndNotes() throws {
    let source = try makeDatabase()
    let destination = try makeDatabase()
    let (work, projects, keep, inWork, inProjects, trashed) = try source.write { db in
      let work = try Folder.create(named: "Work", in: nil, db: db)
      let projects = try Folder.create(named: "Projects", in: work.id, db: db)
      let keep = try Folder.create(named: "Keep", in: nil, db: db)
      let inWork = try Note.create(in: work.id, body: "A", db: db)
      let inProjects = try Note.create(in: projects.id, body: "B", db: db)
      let trashed = try Note.create(in: projects.id, body: "C", db: db)
      try Note.trash(trashed.id, db: db)
      _ = try Note.create(in: keep.id, body: "D", db: db)
      return (work.id, projects.id, keep.id, inWork.id, inProjects.id, trashed.id)
    }
    let target = try destination.write { db in try Folder.create(named: "Archive", in: nil, db: db).id }

    // The note inside Work is selected too; it just moves with its folder.
    try Transfer.move(notes: [inProjects], folders: [work], from: source, to: destination, into: target)

    try destination.read { db throws in
      let folders = Dictionary(uniqueKeysWithValues: try Folder.all.fetchAll(db).map { ($0.id, $0) })
      #expect(folders[work]?.parentID == target)
      #expect(folders[projects]?.parentID == work)
      #expect(try Note.find(inWork).fetchOne(db)?.folderID == work)
      #expect(try Note.find(inProjects).fetchOne(db)?.folderID == projects)
      #expect(try Note.find(trashed).fetchOne(db)?.isTrashed == true)
    }
    try source.read { db throws in
      #expect(try Folder.all.fetchAll(db).map(\.id) == [keep])
      #expect(try Note.all.fetchAll(db).map(\.body) == ["D"])
    }
  }

  @Test func retryAfterPartialMoveDoesNotFail() throws {
    let source = try makeDatabase()
    let destination = try makeDatabase()
    let noteID = try source.write { db in
      let note = try Note.create(in: nil, body: "# Twice", db: db)
      try Note.addTag(named: "x", to: note.id, db: db)
      return note.id
    }
    // As if a first attempt copied but didn't delete.
    try Transfer.move(notes: [noteID], folders: [], from: source, to: destination, into: nil)
    try source.write { db in
      try Note.insert { Note(id: noteID, title: "Twice", body: "# Twice", createdAt: Date(), modifiedAt: Date()) }.execute(db)
      try Note.addTag(named: "x", to: noteID, db: db)
    }
    try Transfer.move(notes: [noteID], folders: [], from: source, to: destination, into: nil)
    try destination.read { db throws in
      #expect(try Note.all.fetchAll(db).count == 1)
      #expect(try NoteTag.all.fetchAll(db).count == 1)
    }
    #expect(try source.read { db in try Note.all.fetchAll(db) }.isEmpty)
  }
}

/// An image of the given size, encoded as `type` (e.g. PNG or JPEG), opaque unless `alpha`.
private func makeImage(width: Int, height: Int, type: UTType = .png, alpha: Bool = false) throws -> Data {
  let context = try #require(CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
  ))
  context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha ? 0.5 : 1))
  context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  let image = try #require(context.makeImage())
  let data = NSMutableData()
  let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
  CGImageDestinationAddImage(destination, image, nil)
  #expect(CGImageDestinationFinalize(destination))
  return data as Data
}

private func pixelSize(of data: Data) throws -> PixelSize {
  let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
  let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
  return PixelSize(
    width: try #require(properties[kCGImagePropertyPixelWidth] as? Int),
    height: try #require(properties[kCGImagePropertyPixelHeight] as? Int)
  )
}

@Suite struct AttachmentTests {
  @Test func smallImageIsKeptAsItIs() throws {
    let png = try makeImage(width: 800, height: 600)
    let prepared = try Attachment.prepare(data: png, filename: "Screenshot.png")
    #expect(prepared.data == png)
    #expect(prepared.filename == "Screenshot.png")
    #expect(prepared.uti == UTType.png.identifier)
    #expect(prepared.resize == nil)
  }

  @Test func largePhotoIsDownscaledToJPEG() throws {
    let photo = try makeImage(width: 4000, height: 3000, type: .jpeg)
    let prepared = try Attachment.prepare(data: photo, filename: "IMG_1234.HEIC", uti: UTType.jpeg.identifier)
    #expect(prepared.filename == "IMG_1234.jpeg")
    #expect(prepared.uti == UTType.jpeg.identifier)
    #expect(try pixelSize(of: prepared.data) == PixelSize(width: 2000, height: 1500))
    #expect(prepared.resize?.originalSize == PixelSize(width: 4000, height: 3000))
    #expect(prepared.resize?.newSize == PixelSize(width: 2000, height: 1500))
    #expect(prepared.resize?.originalBytes == photo.count)
  }

  @Test func largeTransparentImageStaysPNG() throws {
    let png = try makeImage(width: 3000, height: 1000, alpha: true)
    let prepared = try Attachment.prepare(data: png, filename: "diagram.png")
    #expect(prepared.uti == UTType.png.identifier)
    #expect(try pixelSize(of: prepared.data) == PixelSize(width: 2000, height: 667))
  }

  @Test func otherFilesAreKeptAndTyped() throws {
    let pdf = Data("%PDF-1.4 not really".utf8)
    let prepared = try Attachment.prepare(data: pdf, filename: "Manual.pdf")
    #expect(prepared.data == pdf)
    #expect(prepared.uti == UTType.pdf.identifier)
    #expect(prepared.resize == nil)
  }

  @Test func tooLargeIsRefused() {
    let big = Data(count: Attachment.maximumBytes + 1)
    #expect(throws: AttachmentError.tooLarge(bytes: Attachment.maximumBytes + 1)) {
      try Attachment.prepare(data: big, filename: "huge.zip")
    }
  }

  @Test func addAndLink() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# Trip", db: db)
      let image = try Attachment.add(try Attachment.prepare(data: try makeImage(width: 10, height: 10), filename: "a [1].png"), to: note.id, db: db)
      let file = try Attachment.add(try Attachment.prepare(data: Data("x".utf8), filename: "notes.pdf"), to: note.id, db: db)
      #expect(image.isImage)
      #expect(!file.isImage)
      #expect(image.markdownLink == "![a \\[1\\].png](breve-attachment://\(image.id.uuidString))")
      #expect(file.markdownLink == "[notes.pdf](breve-attachment://\(file.id.uuidString))")
      let text = "# Trip\n\(image.markdownLink)\n\(file.markdownLink)\n\(image.markdownLink)"
      #expect(Attachment.ids(in: text) == [image.id, file.id])
      // Deleted with the note.
      try Note.find(note.id).delete().execute(db)
      #expect(try Attachment.all.fetchAll(db).isEmpty)
    }
  }

  @Test func restoreAsNewNoteCopiesAttachments() throws {
    let database = try makeDatabase()
    try database.write { db in
      let note = try Note.create(in: nil, body: "# Trip", db: db)
      let image = try Attachment.add(try Attachment.prepare(data: try makeImage(width: 10, height: 10), filename: "beach.png"), to: note.id, db: db)
      try Note.updateBody(note.id, to: "# Trip\n\(image.markdownLink)", db: db)
      try NoteRevision.recordIfChanged(noteID: note.id, deviceName: "A", db: db)
      let revision = try #require(try NoteRevision.all.fetchOne(db))

      let copy = try #require(try Note.createFromRevision(revision.id, deviceName: "A", db: db))
      let copied = try #require(try Attachment.where { $0.noteID.eq(copy.id) }.fetchOne(db))
      #expect(copied.id != image.id)
      #expect(copied.data == image.data)
      #expect(try Note.find(copy.id).fetchOne(db)?.body == "# Trip\n\(copied.markdownLink)")
      // The copy survives the original note being deleted.
      try Note.find(note.id).delete().execute(db)
      #expect(try Attachment.find(copied.id).fetchOne(db) != nil)
    }
  }

  @Test func attachmentsMoveWithTheirNote() throws {
    let source = try makeDatabase()
    let destination = try makeDatabase()
    let (noteID, attachmentID) = try source.write { db in
      let note = try Note.create(in: nil, body: "# Trip", db: db)
      let image = try Attachment.add(try Attachment.prepare(data: try makeImage(width: 10, height: 10), filename: "beach.png"), to: note.id, db: db)
      return (note.id, image.id)
    }
    try Transfer.move(notes: [noteID], folders: [], from: source, to: destination, into: nil)
    #expect(try destination.read { db in try Attachment.find(attachmentID).fetchOne(db)?.noteID } == noteID)
    #expect(try source.read { db in try Attachment.all.fetchAll(db) }.isEmpty)
  }
}

@Suite struct ImportImageTests {
  let created = Date(timeIntervalSince1970: 1_700_000_000)

  /// A stand-in image; restoring compares data, so it needn't be a real picture.
  func image(_ index: Int) -> PreparedAttachment {
    PreparedAttachment(data: Data("image \(index)".utf8), filename: "Image \(index + 1).png", uti: UTType.png.identifier)
  }

  /// Imports one note, as an earlier import (without images) would have.
  func importNote(_ markdown: String, at date: Date? = nil, db: Database) throws -> Note.ID {
    let folder = ImportFolder(name: "Notes", notes: [ImportedNote(markdown: markdown, createdAt: date ?? created, modifiedAt: date ?? created)])
    let result = try Import.write(folder, named: "Apple Notes", deviceName: "Import", db: db)
    return try #require(try Note.where { $0.folderID.eq(result.folderID) }.select(\.id).fetchOne(db))
  }

  func source(_ markdown: String, without plain: String, images: [PreparedAttachment?]) -> ImageRestoreSource {
    ImageRestoreSource(createdAt: created, markdown: markdown, markdownWithoutImages: plain, images: images)
  }

  func links(of noteID: Note.ID, db: Database) throws -> [String: String] {
    let attachments = try Attachment.where { $0.noteID.eq(noteID) }.fetchAll(db)
    return Dictionary(uniqueKeysWithValues: attachments.map { ($0.filename, $0.markdownLink) })
  }

  @Test func importStoresImages() throws {
    let database = try makeDatabase()
    try database.write { db in
      let markdown = "Trip\n\(Import.imagePlaceholder(0))\nEnd \(Import.imagePlaceholder(1))\n"
      let note = ImportedNote(markdown: markdown, createdAt: created, modifiedAt: created, images: [image(0), nil])
      let result = try Import.write(ImportFolder(name: "Notes", notes: [note]), named: "Apple Notes", deviceName: "Import", db: db)
      let stored = try #require(try Note.where { $0.folderID.eq(result.folderID) }.fetchOne(db))
      let link = try #require(try links(of: stored.id, db: db)["Image 1.png"])
      // The image that couldn't be prepared is left out.
      #expect(stored.body == "Trip\n\(link)\nEnd \n")
      #expect(try NoteRevision.where { $0.noteID.eq(stored.id) }.select(\.body).fetchAll(db) == [stored.body])
    }
  }

  @Test func unchangedNoteIsReplaced() throws {
    let database = try makeDatabase()
    try database.write { db in
      let plain = "Trip\nDay one\n\nDay two\n"
      let noteID = try importNote(plain, db: db)
      let restore = source(
        "Trip\nDay one\n\(Import.imagePlaceholder(0))\nDay two\n\(Import.imagePlaceholder(1))\n",
        without: plain,
        images: [image(0), image(1)]
      )
      let outcomes = try Import.restoreImages([restore], deviceName: "Mac", now: created.addingTimeInterval(100), db: db)
      #expect(outcomes == [[.replaced(images: 2, files: 0)]])
      let links = try links(of: noteID, db: db)
      let body = try #require(try Note.find(noteID).select(\.body).fetchOne(db))
      #expect(body == "Trip\nDay one\n\(links["Image 1.png"]!)\nDay two\n\(links["Image 2.png"]!)\n")
      // The import's revision, then the text before and after restoring (the same here).
      let revisions = try RevisionSummary.history(of: noteID).fetchAll(db)
      #expect(revisions.count == 2)
    }
  }

  @Test func editedNoteGetsImagesInContextOrAtTheEnd() throws {
    let database = try makeDatabase()
    try database.write { db in
      let plain = "Trip\nDay one\n\nDay two\n"
      let noteID = try importNote(plain, db: db)
      let edited = "Trip\nDay one\nAdded later\nDay 2\n"
      try Note.updateBody(noteID, to: edited, db: db)
      try NoteRevision.recordIfChanged(noteID: noteID, deviceName: "Mac", db: db)

      let restore = source(
        "Trip\nDay one\n\(Import.imagePlaceholder(0))\nDay two\n\(Import.imagePlaceholder(1))\n",
        without: plain,
        images: [image(0), image(1)]
      )
      let outcomes = try Import.restoreImages([restore], deviceName: "Mac", now: created.addingTimeInterval(100), db: db)
      #expect(outcomes == [[.placed(inContext: 1, appended: 1, files: 0)]])
      let links = try links(of: noteID, db: db)
      let body = try #require(try Note.find(noteID).select(\.body).fetchOne(db))
      #expect(
        body == """
          Trip
          Day one
          \(links["Image 1.png"]!)
          Added later
          Day 2

          \(Import.restoredAttachmentsHeading)
          \(links["Image 2.png"]!)

          """
      )
    }
  }

  @Test func runningAgainChangesNothing() throws {
    let database = try makeDatabase()
    try database.write { db in
      let plain = "Trip\n"
      let noteID = try importNote(plain, db: db)
      let restore = source("Trip\n\(Import.imagePlaceholder(0))\n", without: plain, images: [image(0)])
      _ = try Import.restoreImages([restore], deviceName: "Mac", now: created.addingTimeInterval(100), db: db)
      let body = try Note.find(noteID).select(\.body).fetchOne(db)
      let revisions = try NoteRevision.where { $0.noteID.eq(noteID) }.fetchCount(db)

      let again = try Import.restoreImages([restore], deviceName: "Mac", now: created.addingTimeInterval(200), db: db)
      #expect(again == [[.alreadyRestored]])
      #expect(try Note.find(noteID).select(\.body).fetchOne(db) == body)
      #expect(try NoteRevision.where { $0.noteID.eq(noteID) }.fetchCount(db) == revisions)
      #expect(try Attachment.where { $0.noteID.eq(noteID) }.fetchCount(db) == 1)
    }
  }

  func file(_ name: String) -> PreparedAttachment {
    PreparedAttachment(data: Data("contents of \(name)".utf8), filename: name, uti: UTType.pdf.identifier)
  }

  @Test func importLinksFilesAtTheEnd() throws {
    let database = try makeDatabase()
    try database.write { db in
      let notes = [
        ImportedNote(markdown: "Trip\n\n", createdAt: created, modifiedAt: created, files: [file("Tickets.pdf")]),
        // A note that's only a PDF.
        ImportedNote(markdown: "\n", createdAt: created, modifiedAt: created, files: [file("Scan.pdf")]),
      ]
      let result = try Import.write(ImportFolder(name: "Notes", notes: notes), named: "Apple Notes", deviceName: "Import", db: db)
      let stored = try Note.where { $0.folderID.eq(result.folderID) }.fetchAll(db)
      let links = try Attachment.all.fetchAll(db).reduce(into: [String: String]()) { $0[$1.filename] = $1.markdownLink }
      #expect(Set(stored.map(\.body)) == ["Trip\n\n\(links["Tickets.pdf"]!)\n", "\(links["Scan.pdf"]!)\n"])
    }
  }

  @Test func restoreAddsFilesAtTheEnd() throws {
    let database = try makeDatabase()
    try database.write { db in
      let plain = "Trip\nDay one\n"
      let noteID = try importNote(plain, db: db)
      let restore = ImageRestoreSource(
        createdAt: created,
        markdown: "Trip\n\(Import.imagePlaceholder(0))\nDay one\n",
        markdownWithoutImages: plain,
        images: [image(0)],
        files: [file("Tickets.pdf")]
      )
      // Unedited: the image where it was, the file at the end.
      #expect(try Import.restoreImages([restore], deviceName: "Mac", db: db) == [[.replaced(images: 1, files: 1)]])
      var links = try links(of: noteID, db: db)
      #expect(
        try Note.find(noteID).select(\.body).fetchOne(db)
          == "Trip\n\(links["Image 1.png"]!)\nDay one\n\n\(links["Tickets.pdf"]!)\n"
      )

      // Edited, with a file it doesn't have yet: added at the end under the heading.
      let edited = "Trip\nDay one, edited\n"
      try Note.updateBody(noteID, to: edited, db: db)
      var withMore = restore
      withMore.files.append(file("Map.pdf"))
      #expect(try Import.restoreImages([withMore], deviceName: "Mac", db: db) == [[.placed(inContext: 0, appended: 0, files: 1)]])
      links = try self.links(of: noteID, db: db)
      #expect(
        try Note.find(noteID).select(\.body).fetchOne(db)
          == "\(edited)\n\(Import.restoredAttachmentsHeading)\n\(links["Map.pdf"]!)\n"
      )
      #expect(try Import.restoreImages([withMore], deviceName: "Mac", db: db) == [[.alreadyRestored]])
    }
  }

  @Test func matchingByDateAndTitle() throws {
    let database = try makeDatabase()
    try database.write { db in
      let restore = source("Trip\n\(Import.imagePlaceholder(0))\n", without: "Trip\n", images: [image(0)])

      // Created in another second: no match.
      _ = try importNote("Trip\n", at: created.addingTimeInterval(1), db: db)
      #expect(try Import.matchingNotes(for: restore, db: db).isEmpty)

      // Renamed, but the only note created in that second (to the second): a match.
      let renamed = try importNote("Holiday\n", at: created.addingTimeInterval(0.5), db: db)
      #expect(try Import.matchingNotes(for: restore, db: db).map(\.id) == [renamed])

      // Two notes in that second and neither has the title: ambiguous, so no match.
      let other = try importNote("Shopping\n", db: db)
      #expect(try Import.matchingNotes(for: restore, db: db).isEmpty)

      // The title decides when it's there; trashed notes don't count.
      let trip = try importNote("Trip\nedited\n", db: db)
      #expect(try Import.matchingNotes(for: restore, db: db).map(\.id) == [trip])
      try Note.find(trip).update { $0.isTrashed = true }.execute(db)
      try Note.find(other).update { $0.isTrashed = true }.execute(db)
      #expect(try Import.matchingNotes(for: restore, db: db).map(\.id) == [renamed])
    }
  }
}

@Suite struct FolderDeletionTests {
  @Test func trashHidesFoldersUntilPurged() throws {
    let database = try makeDatabase()
    try database.write { db in
      let parent = try Folder.create(named: "Work", in: nil, db: db)
      let child = try Folder.create(named: "Old", in: parent.id, db: db)
      let note = try Note.create(in: child.id, body: "# Report", db: db)
      try Folder.trash(parent.id, db: db)

      // Hidden, but still there, so the notes' changes can reach iCloud first.
      #expect(try Folder.all.fetchAll(db).isEmpty)
      #expect(try Folder.unscoped.where(\.isPendingDeletion).fetchCount(db) == 2)
      let trashed = try #require(try Note.find(note.id).fetchOne(db))
      #expect(trashed.isTrashed && trashed.folderID == nil)

      #expect(try Folder.purgePendingDeletions(db: db) == .init(deleted: 2, waiting: 0))
      #expect(try Folder.unscoped.fetchCount(db) == 0)
      // Nothing left to do.
      #expect(try Folder.purgePendingDeletions(db: db) == .init())
    }
  }

  @Test func purgeKeepsWhatArrivedAfterTheDelete() throws {
    let database = try makeDatabase()
    try database.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      try Folder.trash(folder.id, db: db)
      // Meanwhile, on another Mac: a note and a subfolder added to the folder.
      let note = try Note.create(in: folder.id, body: "# Added elsewhere", db: db)
      let subfolder = try Folder.create(named: "New", in: folder.id, db: db)

      #expect(try Folder.purgePendingDeletions(db: db) == .init(deleted: 0, waiting: 1))
      let kept = try #require(try Note.find(note.id).fetchOne(db))
      #expect(kept.folderID == nil && !kept.isTrashed)
      #expect(try Folder.find(subfolder.id).fetchOne(db)?.parentID == nil)

      // Next pass, once those changes have been sent.
      #expect(try Folder.purgePendingDeletions(db: db) == .init(deleted: 1, waiting: 0))
      #expect(try Folder.all.fetchAll(db).map(\.id) == [subfolder.id])
    }
  }

  @Test func pendingFoldersDontCountForNames() throws {
    let database = try makeDatabase()
    try database.write { db in
      let old = try Folder.create(named: "Apple Notes", in: nil, db: db)
      try Folder.trash(old.id, db: db)
      let result = try Import.write(ImportFolder(name: "Notes"), named: "Apple Notes", deviceName: "Import", db: db)
      #expect(result.folderName == "Apple Notes")
    }
  }
}
