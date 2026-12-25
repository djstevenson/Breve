import Foundation
import SQLiteData

// Images and files in imported notes, and putting them back into notes imported before
// Breve kept them.
//
// The HTML converter (EditorWeb/src/import.js) outputs each image it keeps as a placeholder
// link, `![Image 1](breve-import-image://0)`, where the number indexes the note's images.
// Placeholders are replaced with links to attachments when the note is written.

extension Import {
  /// The URL scheme of placeholder links for images not yet stored as attachments.
  public static let imagePlaceholderScheme = "breve-import-image"

  /// The placeholder link for image `index`, as the converter writes it.
  public static func imagePlaceholder(_ index: Int) -> String {
    "![Image \(index + 1)](\(imagePlaceholderScheme)://\(index))"
  }

  /// Attachments for a note's images. Images that couldn't be prepared (`nil`) have none.
  static func attachments(
    for images: [PreparedAttachment?],
    noteID: Note.ID,
    now: Date
  ) -> [Int: Attachment] {
    var attachments: [Int: Attachment] = [:]
    for (index, image) in images.enumerated() {
      guard let image else { continue }
      attachments[index] = Attachment(prepared: image, noteID: noteID, now: now)
    }
    return attachments
  }

  /// `markdown` with `links` added at the end, each on its own line, after a blank line
  /// (or alone, if the note is empty).
  static func appendingLinks(to markdown: String, _ links: [String], heading: String? = nil) -> String {
    guard !links.isEmpty else { return markdown }
    var lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
    if !lines.isEmpty { lines.append("") }
    if let heading { lines.append(heading) }
    return (lines + links + [""]).joined(separator: "\n")
  }

  /// `markdown` with each placeholder link replaced by its attachment's link, or removed if the
  /// image has no attachment.
  static func replacingImagePlaceholders(in markdown: String, with attachments: [Int: Attachment]) -> String {
    markdown.replacing(/!\[[^\]\n]*\]\(breve-import-image:\/\/(\d+)\)/) { match in
      Int(match.output.1).flatMap { attachments[$0] }?.markdownLink ?? ""
    }
  }
}

// MARK: - Restoring images

/// An Apple note with images, to put its images back into the Breve note imported from it.
public struct ImageRestoreSource: Sendable, Hashable {
  /// When the Apple note was created; imported notes keep this date.
  public var createdAt: Date
  /// The note as Markdown, with a placeholder link for each image.
  public var markdown: String
  /// The note as Markdown without its images, as earlier imports wrote it.
  public var markdownWithoutImages: String
  /// The images, indexed by placeholder number; `nil` for one that can't be attached.
  public var images: [PreparedAttachment?]
  /// Other attached files (PDFs…), which go at the end of the note.
  public var files: [PreparedAttachment]

  public init(
    createdAt: Date,
    markdown: String,
    markdownWithoutImages: String,
    images: [PreparedAttachment?],
    files: [PreparedAttachment] = []
  ) {
    self.createdAt = createdAt
    self.markdown = markdown
    self.markdownWithoutImages = markdownWithoutImages
    self.images = images
    self.files = files
  }
}

/// What restoring images did to one Breve note.
public enum ImageRestoreOutcome: Sendable, Hashable {
  /// The note hadn't been edited since the import, so it was replaced by the note with its
  /// images in place and its files at the end.
  case replaced(images: Int, files: Int)
  /// The note had been edited. Images went after the line they followed in Apple Notes when
  /// that line is still in the note (exactly once), and otherwise at the end; files went at
  /// the end.
  case placed(inContext: Int, appended: Int, files: Int)
  /// The note already has these images and files (e.g. restored before); nothing changed.
  case alreadyRestored
}

extension Import {
  /// The line put above images and files added at the end of an edited note.
  public static let restoredAttachmentsHeading = "Restored from Apple Notes:"

  /// Puts images and files back into the notes imported from `sources`, in this store.
  ///
  /// A source matches the untrashed notes created in the same second whose title is the same as
  /// the source's (without images); if none has that title (the note was renamed), it matches
  /// the only note created in that second, if there's exactly one. Images and files the note
  /// already has an attachment with the same data for are skipped, so running this again
  /// changes nothing.
  /// A revision is recorded before and after each change, so it can be undone from History.
  ///
  /// - Returns: For each source, what happened to each note it matched (empty if none).
  public static func restoreImages(
    _ sources: [ImageRestoreSource],
    deviceName: String,
    now: Date = Date(),
    db: Database
  ) throws -> [[ImageRestoreOutcome]] {
    try sources.map { source in
      try matchingNotes(for: source, db: db).map { note in
        try restoreImages(from: source, into: note, deviceName: deviceName, now: now, db: db)
      }
    }
  }

  /// The notes a source's images belong in.
  static func matchingNotes(for source: ImageRestoreSource, db: Database) throws -> [Note] {
    let start = Date(timeIntervalSince1970: source.createdAt.timeIntervalSince1970.rounded(.down))
    let end = start.addingTimeInterval(1)
    let sameSecond = try Note
      .where { !$0.isTrashed && $0.createdAt.gte(start) && $0.createdAt.lt(end) }
      .fetchAll(db)
    let title = deriveTitle(from: source.markdownWithoutImages)
    let sameTitle = sameSecond.filter { $0.title == title }
    if !sameTitle.isEmpty { return sameTitle }
    return sameSecond.count == 1 ? sameSecond : []
  }

  private static func restoreImages(
    from source: ImageRestoreSource,
    into note: Note,
    deviceName: String,
    now: Date,
    db: Database
  ) throws -> ImageRestoreOutcome {
    let existing = Set(try Attachment.where { $0.noteID.eq(note.id) }.select(\.data).fetchAll(db))
    let missing = source.images.map { image in image.flatMap { existing.contains($0.data) ? nil : $0 } }
    let attachments = Self.attachments(for: missing, noteID: note.id, now: now)
    let files = source.files
      .filter { !existing.contains($0.data) }
      .map { Attachment(prepared: $0, noteID: note.id, now: now) }
    guard !attachments.isEmpty || !files.isEmpty else { return .alreadyRestored }

    let body: String
    let outcome: ImageRestoreOutcome
    if note.body == source.markdownWithoutImages, existing.isEmpty {
      body = appendingLinks(
        to: replacingImagePlaceholders(in: source.markdown, with: attachments),
        files.map(\.markdownLink)
      )
      outcome = .replaced(images: attachments.count, files: files.count)
    } else {
      let placed = placeImages(attachments, from: source.markdown, into: note.body)
      body = appendingLinks(
        to: placed.body,
        placed.appended + files.map(\.markdownLink),
        heading: restoredAttachmentsHeading
      )
      outcome = .placed(inContext: placed.inContext, appended: placed.appended.count, files: files.count)
    }

    try NoteRevision.recordIfChanged(noteID: note.id, deviceName: deviceName, now: now, db: db)
    for attachment in Array(attachments.values) + files {
      try Attachment.insert { attachment }.execute(db)
    }
    try Note.updateBody(note.id, to: body, now: now, db: db)
    // A moment later, so the restored text heads the history even with coarse timestamps.
    try NoteRevision.recordIfChanged(noteID: note.id, deviceName: deviceName, now: now.addingTimeInterval(0.001), db: db)
    return outcome
  }

  /// Inserts links to `attachments` into an edited note. Each image goes after the line that
  /// came before it in `markdown` (the source, with placeholders), if `body` has that line
  /// exactly once; the links of the rest are returned, for adding at the end.
  static func placeImages(
    _ attachments: [Int: Attachment],
    from markdown: String,
    into body: String
  ) -> (body: String, inContext: Int, appended: [String]) {
    let sourceLines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var lineCounts: [String: Int] = [:]
    for line in lines { lineCounts[line, default: 0] += 1 }

    var after: [Int: [String]] = [:]  // body line index → links to insert after it
    var appended: [String] = []
    for (index, attachment) in attachments.sorted(by: { $0.key < $1.key }) {
      let placeholder = "](\(imagePlaceholderScheme)://\(index))"
      let anchor = sourceLines.firstIndex { $0.contains(placeholder) }.flatMap { position in
        // The nearest line above with text, ignoring other images.
        sourceLines[..<position].last {
          !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.contains("](\(imagePlaceholderScheme)://")
        }
      }
      if let anchor, lineCounts[anchor] == 1, let line = lines.firstIndex(of: anchor) {
        after[line, default: []].append(attachment.markdownLink)
      } else {
        appended.append(attachment.markdownLink)
      }
    }

    for (line, links) in after.sorted(by: { $0.key > $1.key }) {
      lines.insert(contentsOf: links, at: line + 1)
    }
    let inContext = after.values.reduce(0) { $0 + $1.count }
    return (lines.joined(separator: "\n"), inContext, appended)
  }
}
