import Foundation
import SQLiteData

// Export to a folder of Markdown files. Planning (names, paths, rewritten text) is separate
// from writing, so it can be tested without touching the disk, and attachment data is only
// read as each file is written.

public enum Export {
  /// What to export.
  public enum Source: Hashable, Sendable {
    /// Every note in a store, written into `directory` (a name relative to the export folder;
    /// empty for the export folder itself), mirroring its folder tree.
    case store(StoreKind, directory: String)
    /// A folder and everything in it, as a subfolder of the export folder.
    case folder(StoreKind, Folder.ID)
    /// A single note, in the export folder.
    case note(StoreKind, Note.ID)
  }

  /// One file or directory to create, relative to the export folder ("/"-separated).
  public struct Entry: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
      case directory
      case note(text: String, createdAt: Date, modifiedAt: Date)
      case attachment(StoreKind, Attachment.ID)
    }

    public var path: String
    public var kind: Kind
  }

  public struct Plan: Hashable, Sendable {
    public var entries: [Entry] = []
    public var noteCount = 0
    public var attachmentCount = 0
    /// Attachment links whose attachment wasn't found; they're left as they are.
    public var unresolvedLinkCount = 0
  }

  /// The folder name for a new export or backup, e.g. "Breve Export 2026-12-26 1530", made
  /// unique among `existing` (compared ignoring case).
  public static func folderName(_ prefix: String, now: Date = Date(), existing: Set<String> = []) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HHmm"
    var names = UniqueNames(existing: existing)
    return names.claim("\(prefix) \(formatter.string(from: now))")
  }

  /// Works out every file to write. `existingNames` are the names already in the export
  /// folder, so nothing there is overwritten.
  public static func plan(
    _ sources: [Source],
    databases: BreveDatabases,
    existingNames: Set<String> = []
  ) throws -> Plan {
    var libraries: [StoreKind: Library] = [:]
    for store in StoreKind.allCases {
      libraries[store] = try databases[store].read { try Library(db: $0) }
    }
    var planner = Planner(libraries: libraries)
    planner.directories[""] = Directory(existing: existingNames)

    // Skip anything inside a folder that's also being exported.
    let selectedFolders = Set(sources.compactMap { source -> FolderKey? in
      if case .folder(let store, let id) = source { FolderKey(store: store, id: id) } else { nil }
    })
    func isInsideSelection(_ store: StoreKind, _ folderID: Folder.ID?) -> Bool {
      guard let library = libraries[store] else { return false }
      return library.ancestors(of: folderID).contains { selectedFolders.contains(FolderKey(store: store, id: $0)) }
    }

    for source in sources {
      switch source {
      case .store(let store, let directory):
        let path = directory.isEmpty ? "" : planner.makeDirectory(named: directory, in: "")
        planner.addContents(of: nil, store: store, to: path)
      case .folder(let store, let id):
        guard let folder = libraries[store]?.folders[id], !isInsideSelection(store, folder.parentID) else { continue }
        planner.addFolder(folder, store: store, to: "")
      case .note(let store, let id):
        guard let note = libraries[store]?.notes.first(where: { $0.id == id }),
              !isInsideSelection(store, note.folderID)
        else { continue }
        planner.addNote(note, store: store, to: "")
      }
    }
    return planner.plan
  }

  /// Writes a plan into `folder`, which must exist. `progress` is called with (done, total)
  /// as notes and attachments are written.
  public static func write(
    _ plan: Plan,
    to folder: URL,
    databases: BreveDatabases,
    progress: (Int, Int) -> Void = { _, _ in }
  ) throws {
    let fileManager = FileManager.default
    let total = plan.noteCount + plan.attachmentCount
    var done = 0
    for entry in plan.entries {
      let url = folder.appending(path: entry.path)
      switch entry.kind {
      case .directory:
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
      case .note(let text, let createdAt, let modifiedAt):
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
        try fileManager.setAttributes([.creationDate: createdAt, .modificationDate: modifiedAt], ofItemAtPath: url.path(percentEncoded: false))
        done += 1
        progress(done, total)
      case .attachment(let store, let id):
        let attachment = try databases[store].read { try Attachment.find(id).fetchOne($0) }
        if let attachment {
          try attachment.data.write(to: url, options: .withoutOverwriting)
          try fileManager.setAttributes([.creationDate: attachment.createdAt, .modificationDate: attachment.createdAt], ofItemAtPath: url.path(percentEncoded: false))
        }
        done += 1
        progress(done, total)
      }
    }
  }

  // MARK: - Names

  /// A file or folder name made safe for the Finder: no "/" or ":", no leading dot, at most
  /// 200 bytes of UTF-8, and "Untitled" if nothing is left.
  static func safeName(_ name: String) -> String {
    var name = String(name.map { character -> Character in
      if character == "/" || character == ":" { return "-" }
      if character.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) { return " " }
      return character
    })
    name = name.trimmingCharacters(in: .whitespaces)
    while name.hasPrefix(".") { name.removeFirst() }
    name = name.trimmingCharacters(in: .whitespaces)
    while name.utf8.count > 200 { name.removeLast() }
    name = name.trimmingCharacters(in: .whitespaces)
    return name.isEmpty ? "Untitled" : name
  }

  /// A Markdown link destination for a relative path: each component percent-encoded, so
  /// spaces and brackets don't end the link.
  static func linkPath(_ components: [String]) -> String {
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "/()[]<>")
    return components
      .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0 }
      .joined(separator: "/")
  }

  /// YAML front matter listing the tags, or "" when there are none.
  static func frontMatter(tags: [String]) -> String {
    guard !tags.isEmpty else { return "" }
    return "---\ntags: [" + tags.map(yamlScalar).joined(separator: ", ") + "]\n---\n"
  }

  /// A tag name as a YAML flow scalar, quoted unless it's plainly a word or phrase.
  static func yamlScalar(_ value: String) -> String {
    let reserved: Set<String> = ["true", "false", "yes", "no", "on", "off", "null", "~", "y", "n"]
    let isPlain = value.wholeMatch(of: /[\p{L}_][\p{L}\p{N}_\-.\/ ]*/) != nil
      && !value.hasSuffix(" ")
      && !reserved.contains(value.lowercased())
    if isPlain { return value }
    let escaped = value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
    return "\"\(escaped)\""
  }
}

// MARK: - Planning

/// A store's notes, folders, tags and attachment names (no attachment data).
private struct Library {
  struct NoteRow: Hashable {
    var id: Note.ID
    var folderID: Folder.ID?
    var title: String
    var body: String
    var createdAt: Date
    var modifiedAt: Date
  }

  var folders: [Folder.ID: Folder] = [:]
  var notes: [NoteRow] = []
  var tags: [Note.ID: [String]] = [:]
  var attachmentNames: [Attachment.ID: String] = [:]

  init(db: Database) throws {
    for folder in try Folder.all.fetchAll(db) { folders[folder.id] = folder }
    notes = try Note.where { !$0.isTrashed }.fetchAll(db).map {
      NoteRow(id: $0.id, folderID: $0.folderID, title: $0.title, body: $0.body, createdAt: $0.createdAt, modifiedAt: $0.modifiedAt)
    }
    let tagRows = try NoteTag
      .join(Tag.all) { $0.tagID.eq($1.id) }
      .select { ($0.noteID, $1.name) }
      .fetchAll(db)
    for (noteID, names) in Dictionary(grouping: tagRows, by: \.0) {
      tags[noteID] = Tags.uniqueSorted(names.map(\.1))
    }
    for (id, filename) in try Attachment.select({ ($0.id, $0.filename) }).fetchAll(db) {
      attachmentNames[id] = filename
    }
  }

  /// The folder a note or folder shows in: its parent, or the top level if that's gone.
  func parent(_ folderID: Folder.ID?) -> Folder.ID? {
    guard let folderID, folders[folderID] != nil else { return nil }
    return folderID
  }

  /// `folderID` and the folders above it.
  func ancestors(of folderID: Folder.ID?) -> [Folder.ID] {
    var result: [Folder.ID] = []
    var current = parent(folderID)
    while let id = current, !result.contains(id) {
      result.append(id)
      current = parent(folders[id]?.parentID)
    }
    return result
  }
}

private struct FolderKey: Hashable {
  var store: StoreKind
  var id: Folder.ID
}

/// Names claimed so far in one directory, compared ignoring case (as APFS does).
private struct UniqueNames {
  var used: Set<String>

  init(existing: Set<String> = []) {
    used = Set(existing.map { $0.lowercased() })
  }

  /// `base + ext`, or `base 2 + ext`, `base 3 + ext`… whichever is free first.
  mutating func claim(_ base: String, extension ext: String = "") -> String {
    var candidate = base + ext
    var number = 2
    while used.contains(candidate.lowercased()) {
      candidate = "\(base) \(number)\(ext)"
      number += 1
    }
    used.insert(candidate.lowercased())
    return candidate
  }
}

/// A directory in the export: the names used in it, and its attachments folder.
private struct Directory {
  var names: UniqueNames
  var attachmentNames = UniqueNames()
  /// Attachments already written to this directory's attachments folder, by ID.
  var attachments: [Attachment.ID: String] = [:]
  var hasAttachmentsFolder = false

  init(existing: Set<String> = []) {
    names = UniqueNames(existing: existing)
    // Keep the name free for the attachments folder.
    names.used.insert(Planner.attachmentsFolder)
  }
}

private struct Planner {
  static let attachmentsFolder = "attachments"

  let libraries: [StoreKind: Library]
  var directories: [String: Directory] = [:]
  var plan = Export.Plan()

  init(libraries: [StoreKind: Library]) {
    self.libraries = libraries
  }

  /// Claims a subdirectory of `parent` and plans its creation; returns its path.
  mutating func makeDirectory(named name: String, in parent: String) -> String {
    let claimed = directories[parent, default: Directory()].names.claim(Export.safeName(name))
    let path = join(parent, claimed)
    directories[path] = Directory()
    plan.entries.append(Export.Entry(path: path, kind: .directory))
    return path
  }

  mutating func addFolder(_ folder: Folder, store: StoreKind, to parent: String) {
    let path = makeDirectory(named: folder.name, in: parent)
    addContents(of: folder.id, store: store, to: path)
  }

  /// The notes and subfolders shown in `folderID` (nil: the top level), sorted as in the
  /// sidebar so numbering is predictable.
  mutating func addContents(of folderID: Folder.ID?, store: StoreKind, to path: String) {
    guard let library = libraries[store] else { return }
    let notes = library.notes
      .filter { library.parent($0.folderID) == folderID }
      .sorted { Planner.precedes($0.title, $1.title) }
    for note in notes { addNote(note, store: store, to: path) }
    let subfolders = library.folders.values
      .filter { $0.id != folderID && library.parent($0.parentID) == folderID }
      .sorted { Planner.precedes($0.name, $1.name) }
    for folder in subfolders { addFolder(folder, store: store, to: path) }
  }

  mutating func addNote(_ note: Library.NoteRow, store: StoreKind, to path: String) {
    var body = note.body
    for id in Attachment.ids(in: note.body) {
      guard let filename = attachmentFilename(id, preferring: store, in: path) else {
        plan.unresolvedLinkCount += 1
        continue
      }
      let link = Export.linkPath([Self.attachmentsFolder, filename])
      body = body.replacingOccurrences(of: "\(Attachment.scheme)://\(id.uuidString)", with: link, options: .caseInsensitive)
    }
    let tags = libraries[store]?.tags[note.id] ?? []
    let name = directories[path, default: Directory()].names.claim(Export.safeName(note.title), extension: ".md")
    plan.entries.append(Export.Entry(
      path: join(path, name),
      kind: .note(text: Export.frontMatter(tags: tags) + body, createdAt: note.createdAt, modifiedAt: note.modifiedAt)
    ))
    plan.noteCount += 1
  }

  /// The attachment's filename in `path`'s attachments folder, planning the file the first
  /// time; nil if no store has it.
  mutating func attachmentFilename(_ id: Attachment.ID, preferring store: StoreKind, in path: String) -> String? {
    if let existing = directories[path]?.attachments[id] { return existing }
    let stores = [store] + StoreKind.allCases.filter { $0 != store }
    guard let owner = stores.first(where: { libraries[$0]?.attachmentNames[id] != nil }),
          let original = libraries[owner]?.attachmentNames[id]
    else { return nil }

    var directory = directories[path, default: Directory()]
    let folder = join(path, Self.attachmentsFolder)
    if !directory.hasAttachmentsFolder {
      directory.hasAttachmentsFolder = true
      plan.entries.append(Export.Entry(path: folder, kind: .directory))
    }
    let safe = Export.safeName(original)
    let ext = (safe as NSString).pathExtension
    let base = ext.isEmpty ? safe : String(safe.dropLast(ext.count + 1))
    let filename = directory.attachmentNames.claim(base, extension: ext.isEmpty ? "" : ".\(ext)")
    directory.attachments[id] = filename
    directories[path] = directory
    plan.entries.append(Export.Entry(path: join(folder, filename), kind: .attachment(owner, id)))
    plan.attachmentCount += 1
    return filename
  }

  /// Finder order, with ties (names differing only in case) broken so numbering is stable.
  static func precedes(_ a: String, _ b: String) -> Bool {
    switch a.localizedStandardCompare(b) {
    case .orderedAscending: true
    case .orderedDescending: false
    case .orderedSame: a < b
    }
  }

  private func join(_ parent: String, _ name: String) -> String {
    parent.isEmpty ? name : "\(parent)/\(name)"
  }
}
