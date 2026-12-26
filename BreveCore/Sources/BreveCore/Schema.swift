import Foundation
import SQLiteData

// All tables follow SyncEngine's rules so they can sync later without a migration:
// UUID primary keys, no UNIQUE indexes, defaults on NOT NULL columns, and no
// reserved CloudKit column names (e.g. `creationDate`, `modificationDate`).

/// A folder in one store's hierarchy. `parentID == nil` means top level of the store.
///
/// Deleting a folder first marks it `isPendingDeletion` (see `Folder.trash`); such folders are
/// left out of every query unless it starts from `Folder.unscoped`.
@Table
public nonisolated struct Folder: Hashable, Identifiable, Sendable {
  /// Folders that aren't waiting to be deleted.
  public static let all = Self.where { !$0.isPendingDeletion }

  public let id: UUID
  public var parentID: Folder.ID?
  public var name = ""
  public var isPendingDeletion = false

  public init(id: UUID, parentID: Folder.ID? = nil, name: String = "", isPendingDeletion: Bool = false) {
    self.id = id
    self.parentID = parentID
    self.name = name
    self.isPendingDeletion = isPendingDeletion
  }
}

/// A Markdown note. `folderID == nil` means the note sits at the top level of its store.
@Table
public nonisolated struct Note: Hashable, Identifiable, Sendable {
  public let id: UUID
  public var folderID: Folder.ID?
  /// Derived from `body` by BreveCore on every save (see `deriveTitle(from:)`).
  /// Cached so the sidebar tree doesn't need to load full bodies. Never edited directly.
  public var title = ""
  public var body = ""
  public var createdAt: Date
  public var modifiedAt: Date
  public var isTrashed = false
  /// When the note was moved to the trash; it's deleted for good `Note.trashRetentionDays`
  /// later. `nil` for notes not in the trash (and ones trashed before this was recorded).
  public var trashedAt: Date?

  public init(
    id: UUID,
    folderID: Folder.ID? = nil,
    title: String = "",
    body: String = "",
    createdAt: Date,
    modifiedAt: Date,
    isTrashed: Bool = false,
    trashedAt: Date? = nil
  ) {
    self.id = id
    self.folderID = folderID
    self.title = title
    self.body = body
    self.createdAt = createdAt
    self.modifiedAt = modifiedAt
    self.isTrashed = isTrashed
    self.trashedAt = trashedAt
  }
}

/// An immutable snapshot of a note's body. Insert-only, so revisions never conflict when synced.
@Table
public nonisolated struct NoteRevision: Hashable, Identifiable, Sendable {
  public let id: UUID
  public var noteID: Note.ID
  public var body = ""
  public var createdAt: Date
  public var deviceName = ""

  public init(id: UUID, noteID: Note.ID, body: String, createdAt: Date, deviceName: String) {
    self.id = id
    self.noteID = noteID
    self.body = body
    self.createdAt = createdAt
    self.deviceName = deviceName
  }
}

/// A user-defined tag. Names aren't unique in the schema; the UI merges tags by name,
/// ignoring case. (Not used until milestone 3.)
@Table
public nonisolated struct Tag: Hashable, Identifiable, Sendable {
  public let id: UUID
  public var name = ""
}

/// Links a note to a tag in the same store. (Not used until milestone 3.)
@Table
public nonisolated struct NoteTag: Hashable, Identifiable, Sendable {
  public let id: UUID
  public var noteID: Note.ID
  public var tagID: Tag.ID
}

/// A file attached to a note, referenced from Markdown as `breve-attachment://<id>`.
/// Kept in its own table so note rows stay small. (Not used until milestone 5.)
@Table
public nonisolated struct Attachment: Hashable, Identifiable, Sendable {
  public let id: UUID
  public var noteID: Note.ID
  public var filename = ""
  public var uti = ""
  public var data: Data
  public var createdAt: Date
}

/// Full-text index over notes (FTS5, unicode61 tokenizer with diacritics removed).
/// Kept current by temporary triggers (see `installTriggers`), never synced.
/// Rows refer to notes by `noteID`, and their rowid is the note's key in `noteSearchKeys`
/// (an INTEGER PRIMARY KEY, which `VACUUM` keeps; the notes table's own rowids may change).
@Table
public nonisolated struct NoteText: FTS5 {
  public let noteID: Note.ID
  public let title: String
  public let body: String
}

/// Trigram full-text index of note bodies, for exact substring search (`Search.lines`).
/// Kept current by temporary triggers, like `NoteText`; never synced.
@Table
public nonisolated struct NoteTrigram: FTS5 {
  public let noteID: Note.ID
  public let body: String
}
