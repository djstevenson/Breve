import Foundation
import SQLiteData

/// A folder of notes read from another app, ready to write into a Breve store.
public struct ImportFolder: Sendable, Hashable {
  public var name: String
  public var folders: [ImportFolder]
  public var notes: [ImportedNote]

  public init(name: String, folders: [ImportFolder] = [], notes: [ImportedNote] = []) {
    self.name = name
    self.folders = folders
    self.notes = notes
  }

  /// Notes in this folder and all its subfolders.
  public var totalNoteCount: Int {
    notes.count + folders.reduce(0) { $0 + $1.totalNoteCount }
  }
}

/// A note read from another app, already converted to Markdown.
public struct ImportedNote: Sendable, Hashable {
  /// The text, with a placeholder link for each image (`Import.imagePlaceholder`).
  public var markdown: String
  public var createdAt: Date
  public var modifiedAt: Date
  /// The images, indexed by placeholder number; `nil` for one that couldn't be prepared,
  /// whose link is removed.
  public var images: [PreparedAttachment?]
  /// Other attached files (PDFs…), linked at the end of the note.
  public var files: [PreparedAttachment]

  public init(
    markdown: String,
    createdAt: Date,
    modifiedAt: Date,
    images: [PreparedAttachment?] = [],
    files: [PreparedAttachment] = []
  ) {
    self.markdown = markdown
    self.createdAt = createdAt
    self.modifiedAt = modifiedAt
    self.images = images
    self.files = files
  }
}

public enum Import {
  public struct Result: Sendable, Hashable {
    /// The top-level folder holding everything imported.
    public var folderID: Folder.ID
    public var folderName: String
    public var noteCount: Int
  }

  /// Writes `root` into a store as a new top-level folder, keeping its folder hierarchy and
  /// each note's dates. Images and files become attachments of their notes; files are linked
  /// at the end of the note, as Apple Notes doesn't say where they were. Every note gets an initial
  /// revision, so later edits can be compared with what was imported.
  ///
  /// Call inside a single write transaction, so a failed import leaves nothing behind.
  ///
  /// - Parameter name: The top folder's name. If a top-level folder already has it, " 2",
  ///   " 3"… is added.
  @discardableResult
  public static func write(
    _ root: ImportFolder,
    named name: String,
    deviceName: String,
    db: Database
  ) throws -> Result {
    let existing = Set(
      try Folder.where { $0.parentID.is(nil) }.select(\.name).fetchAll(db)
    )
    var folderName = name
    var suffix = 2
    while existing.contains(folderName) {
      folderName = "\(name) \(suffix)"
      suffix += 1
    }

    var noteCount = 0
    func write(_ folder: ImportFolder, named name: String, in parentID: Folder.ID?) throws -> Folder.ID {
      let created = try Folder.create(named: name, in: parentID, db: db)
      for note in folder.notes {
        let noteID = UUID()
        let attachments = attachments(for: note.images, noteID: noteID, now: note.createdAt)
        let files = note.files.map { Attachment(prepared: $0, noteID: noteID, now: note.createdAt) }
        let body = appendingLinks(
          to: replacingImagePlaceholders(in: note.markdown, with: attachments),
          files.map(\.markdownLink)
        )
        let inserted = try Note.create(
          in: created.id,
          body: body,
          id: noteID,
          now: note.createdAt,
          modifiedAt: note.modifiedAt,
          db: db
        )
        for attachment in Array(attachments.values) + files {
          try Attachment.insert { attachment }.execute(db)
        }
        try NoteRevision.recordIfChanged(
          noteID: inserted.id,
          deviceName: deviceName,
          now: note.modifiedAt,
          db: db
        )
        noteCount += 1
      }
      for subfolder in folder.folders {
        _ = try write(subfolder, named: subfolder.name, in: created.id)
      }
      return created.id
    }

    let folderID = try write(root, named: folderName, in: nil)
    return Result(folderID: folderID, folderName: folderName, noteCount: noteCount)
  }
}
