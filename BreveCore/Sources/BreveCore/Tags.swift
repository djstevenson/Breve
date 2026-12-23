import Foundation
import SQLiteData

// Tags are labels kept apart from the note text. Each store has its own `tags` table; the UI
// treats tags with the same name (ignoring case) as one tag, within a store and across stores.
// Matching is done in Swift with `caseInsensitiveCompare`, because SQLite's `lower()` only
// folds ASCII. A store holds few tags, so loading them all is cheap.

extension Tag {
  /// The longest tag name, in characters.
  public static let maximumNameLength = 100

  /// Cleans up a tag name as typed: trims and collapses whitespace, drops a leading `#`, and
  /// caps the length. Returns `nil` if nothing is left.
  public static func normalizedName(_ name: String) -> String? {
    var text = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    while text.hasPrefix("#") { text.removeFirst() }
    text = text.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return nil }
    return String(text.prefix(maximumNameLength))
  }

  /// Whether two tag names are the same tag.
  public static func namesMatch(_ a: String, _ b: String) -> Bool {
    a.caseInsensitiveCompare(b) == .orderedSame
  }

  /// Every tag in this store whose name matches `name`, ignoring case. (Normally one, but
  /// sync can create duplicates, since there are no UNIQUE constraints.)
  static func matching(_ name: String, db: Database) throws -> [Tag] {
    try Tag.all.fetchAll(db).filter { namesMatch($0.name, name) }
  }

  /// Renames a tag in this store. Every case variant is renamed; if another tag already has
  /// the new name, the tags are merged.
  public static func rename(_ name: String, to newName: String, db: Database) throws {
    guard let newName = normalizedName(newName) else { return }
    let sources = try matching(name, db: db)
    guard !sources.isEmpty else { return }
    // Keep an existing tag with the new name (merging into it), or else the first source.
    let keeper = try matching(newName, db: db).first ?? sources[0]
    try Tag.find(keeper.id).update { $0.name = newName }.execute(db)
    for tag in sources where tag.id != keeper.id {
      try mergeLinks(from: tag.id, into: keeper.id, db: db)
    }
    // Other case variants of the new name (e.g. sync duplicates) merge too.
    for tag in try matching(newName, db: db) where tag.id != keeper.id {
      try mergeLinks(from: tag.id, into: keeper.id, db: db)
    }
  }

  /// Deletes a tag (every case variant) from this store. Notes are untouched; their links
  /// to the tag are removed by the foreign key cascade.
  public static func delete(named name: String, db: Database) throws {
    let ids = try matching(name, db: db).map(\.id)
    guard !ids.isEmpty else { return }
    try Tag.where { $0.id.in(ids) }.delete().execute(db)
  }

  /// Moves `from`'s links to `into`, dropping links the note already has, then deletes `from`.
  private static func mergeLinks(from: Tag.ID, into: Tag.ID, db: Database) throws {
    let alreadyLinked = try NoteTag.where { $0.tagID.eq(into) }.select(\.noteID).fetchAll(db)
    try NoteTag
      .where { $0.tagID.eq(from) && !$0.noteID.in(alreadyLinked) }
      .update { $0.tagID = into }
      .execute(db)
    try Tag.find(from).delete().execute(db)
  }
}

extension Note {
  /// Adds a tag to a note, creating the tag if this store doesn't have it yet. Does nothing
  /// if the note already has the tag (in any case variant).
  public static func addTag(named name: String, to noteID: Note.ID, db: Database) throws {
    guard let name = Tag.normalizedName(name) else { return }
    let existing = try Tag.matching(name, db: db)
    if !existing.isEmpty {
      let linked = try NoteTag
        .where { $0.noteID.eq(noteID) && $0.tagID.in(existing.map(\.id)) }
        .fetchCount(db)
      if linked > 0 { return }
    }
    let tagID: Tag.ID
    if let tag = existing.first {
      tagID = tag.id
    } else {
      tagID = UUID()
      try Tag.insert { Tag(id: tagID, name: name) }.execute(db)
    }
    try NoteTag.insert { NoteTag(id: UUID(), noteID: noteID, tagID: tagID) }.execute(db)
  }

  /// Removes a tag (every case variant) from a note. The tag itself is kept.
  public static func removeTag(named name: String, from noteID: Note.ID, db: Database) throws {
    let ids = try Tag.matching(name, db: db).map(\.id)
    guard !ids.isEmpty else { return }
    try NoteTag.where { $0.noteID.eq(noteID) && $0.tagID.in(ids) }.delete().execute(db)
  }

  /// The note's tag names, without duplicates, sorted.
  public static func tagNames(of noteID: Note.ID, db: Database) throws -> [String] {
    let names = try NoteTag
      .where { $0.noteID.eq(noteID) }
      .join(Tag.all) { $0.tagID.eq($1.id) }
      .select { $1.name }
      .fetchAll(db)
    return Tags.uniqueSorted(names)
  }
}

// MARK: - Merged tags for the UI

/// A note carrying a tag: one row of `TagUse.untrashed`.
@Selection
public nonisolated struct TagUse: Hashable, Sendable {
  public let tagName: String
  public let noteID: Note.ID
  public let folderID: Folder.ID?
  public let title: String
}

extension TagUse {
  /// Every (tag, note) pair in a store, excluding trashed notes.
  public static var untrashed: Select<TagUse, NoteTag, (Tag, Note)> {
    NoteTag
      .join(Tag.all) { $0.tagID.eq($1.id) }
      .join(Note.all) { $0.noteID.eq($2.id) }
      .where { _, _, note in !note.isTrashed }
      .select { _, tag, note in
        TagUse.Columns(tagName: tag.name, noteID: note.id, folderID: note.folderID, title: note.title)
      }
  }
}

/// A tag as the UI shows it: tags with the same name (ignoring case) from both stores, merged.
public struct MergedTag: Hashable, Identifiable, Sendable {
  public struct Note: Hashable, Identifiable, Sendable {
    public let store: StoreKind
    public let summary: NoteSummary
    public var id: SearchHit.ID { SearchHit.ID(store: store, noteID: summary.id) }
  }

  /// The display name: the spelling used on the most notes.
  public let name: String
  /// Untrashed notes with this tag, sorted by title.
  public let notes: [Note]

  /// Tags are identified by their name, ignoring case.
  public var id: String { name.lowercased() }
}

public enum Tags {
  /// Merges tag names and uses from several stores into one list, sorted by name. Tags with
  /// no notes are included (with no notes), so they can be renamed or deleted.
  public static func merge(names: [String], uses: [(StoreKind, TagUse)]) -> [MergedTag] {
    // Group case variants under a folded key.
    func key(_ name: String) -> String { name.folding(options: [.caseInsensitive], locale: nil) }

    var spellings: [String: [String: Int]] = [:]
    var notes: [String: [MergedTag.Note]] = [:]
    var seen: Set<String> = []
    for name in names {
      spellings[key(name), default: [:]][name, default: 0] += 0
    }
    for (store, use) in uses {
      let k = key(use.tagName)
      spellings[k, default: [:]][use.tagName, default: 0] += 1
      // A note linked to two case variants is listed once.
      guard seen.insert("\(k)|\(store.rawValue)|\(use.noteID)").inserted else { continue }
      notes[k, default: []].append(
        MergedTag.Note(
          store: store,
          summary: NoteSummary(id: use.noteID, folderID: use.folderID, title: use.title)
        )
      )
    }

    return spellings.map { k, variants in
      // Most used spelling; ties go to the alphabetically first.
      let name = variants.max { a, b in
        a.value != b.value ? a.value < b.value : a.key > b.key
      }!.key
      let sortedNotes = (notes[k] ?? []).sorted {
        $0.summary.title.localizedStandardCompare($1.summary.title) == .orderedAscending
      }
      return MergedTag(name: name, notes: sortedNotes)
    }
    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// Names without case-insensitive duplicates, sorted.
  static func uniqueSorted(_ names: [String]) -> [String] {
    var seen: Set<String> = []
    return names
      .filter { seen.insert($0.folding(options: [.caseInsensitive], locale: nil)).inserted }
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }
}
