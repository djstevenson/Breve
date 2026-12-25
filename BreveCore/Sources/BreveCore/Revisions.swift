import Foundation
import SQLiteData

// Revision history: listing a note's revisions, restoring one, and making a new note from one.
// Revisions are recorded by `NoteRevision.recordIfChanged` (NoteOperations.swift).

/// A revision without its body, for listing a note's history cheaply.
@Selection
public nonisolated struct RevisionSummary: Hashable, Identifiable, Sendable {
  public let id: NoteRevision.ID
  public let noteID: Note.ID
  public let createdAt: Date
  public let deviceName: String
}

extension RevisionSummary {
  /// A note's revisions, newest first.
  public static func history(of noteID: Note.ID) -> Select<RevisionSummary, NoteRevision, ()> {
    NoteRevision
      .where { $0.noteID.eq(noteID) }
      .order { $0.createdAt.desc() }
      .select {
        RevisionSummary.Columns(id: $0.id, noteID: $0.noteID, createdAt: $0.createdAt, deviceName: $0.deviceName)
      }
  }
}

extension NoteRevision {
  /// The text of a revision, or `nil` if it doesn't exist.
  public static func body(of id: NoteRevision.ID, db: Database) throws -> String? {
    try NoteRevision.find(id).select(\.body).fetchOne(db)
  }
}

extension Note {
  /// Puts a revision's text back into its note.
  ///
  /// The current text is recorded as a revision first, so the restore can itself be undone,
  /// and the restored text is recorded after it, so it heads the history. Does nothing if
  /// the note already has the revision's text.
  ///
  /// - Returns: `true` if the note changed.
  @discardableResult
  public static func restore(
    toRevision revisionID: NoteRevision.ID,
    deviceName: String,
    now: Date = Date(),
    db: Database
  ) throws -> Bool {
    guard
      let revision = try NoteRevision.find(revisionID).fetchOne(db),
      let current = try Note.find(revision.noteID).select(\.body).fetchOne(db),
      current != revision.body
    else { return false }
    try NoteRevision.recordIfChanged(noteID: revision.noteID, deviceName: deviceName, now: now, db: db)
    try Note.updateBody(revision.noteID, to: revision.body, now: now, db: db)
    // A moment later, so the restored text sorts first even with coarse timestamps.
    try NoteRevision.recordIfChanged(
      noteID: revision.noteID,
      deviceName: deviceName,
      now: now.addingTimeInterval(0.001),
      db: db
    )
    return true
  }

  /// Creates a note from a revision's text, in the same folder as the revision's note, with
  /// an initial revision. Attachments the text links to are copied to the new note, so it
  /// doesn't depend on the old one. Returns `nil` if the revision (or its note) doesn't exist.
  public static func createFromRevision(
    _ revisionID: NoteRevision.ID,
    deviceName: String,
    id: UUID = UUID(),
    now: Date = Date(),
    db: Database
  ) throws -> Note? {
    guard
      let revision = try NoteRevision.find(revisionID).fetchOne(db),
      let folderID = try Note.find(revision.noteID).select(\.folderID).fetchOne(db)
    else { return nil }
    var note = try Note.create(in: folderID, body: revision.body, id: id, now: now, db: db)
    let body = try Attachment.copyLinked(in: revision.body, to: note.id, now: now, db: db)
    if body != note.body {
      try Note.updateBody(note.id, to: body, now: now, db: db)
      note.body = body
    }
    try NoteRevision.recordIfChanged(noteID: note.id, deviceName: deviceName, now: now, db: db)
    return note
  }
}
