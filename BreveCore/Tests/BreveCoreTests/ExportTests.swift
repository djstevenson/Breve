import Foundation
import SQLiteData
import Testing

@testable import BreveCore

@Suite struct ExportTests {
  let created = Date(timeIntervalSince1970: 1_700_000_000)
  let modified = Date(timeIntervalSince1970: 1_800_000_000)

  /// The planned note files, by path.
  func notes(_ plan: Export.Plan) -> [String: String] {
    var result: [String: String] = [:]
    for entry in plan.entries {
      if case .note(let text, _, _) = entry.kind { result[entry.path] = text }
    }
    return result
  }

  func paths(_ plan: Export.Plan) -> [String] { plan.entries.map(\.path) }

  @Test func safeNames() {
    #expect(Export.safeName("a/b: c") == "a-b- c")
    #expect(Export.safeName("  .hidden ") == "hidden")
    #expect(Export.safeName("") == "Untitled")
    #expect(Export.safeName("line\nbreak") == "line break")
    #expect(Export.safeName(String(repeating: "日", count: 100)).utf8.count <= 200)
  }

  @Test func yamlQuoting() {
    #expect(Export.frontMatter(tags: []) == "")
    #expect(Export.frontMatter(tags: ["work", "to do", "a: b", "2026", "yes", "say \"hi\""])
      == "---\ntags: [work, to do, \"a: b\", \"2026\", \"yes\", \"say \\\"hi\\\"\"]\n---\n")
  }

  @Test func mirrorsTheFolderTreeAndSkipsTrash() throws {
    let databases = try BreveDatabases.inMemory()
    try databases.synced.write { db in
      let work = try Folder.create(named: "Work", in: nil, db: db)
      let sub = try Folder.create(named: "Projects", in: work.id, db: db)
      let gone = try Folder.create(named: "Gone", in: nil, db: db)
      try Folder.where { $0.id.eq(gone.id) }.update { $0.isPendingDeletion = true }.execute(db)
      try Note.create(in: nil, body: "# Top", db: db)
      try Note.create(in: work.id, body: "# Plan", db: db)
      try Note.create(in: sub.id, body: "# Breve", db: db)
      let trashed = try Note.create(in: nil, body: "# Trashed", db: db)
      try Note.trash(trashed.id, db: db)
    }
    try databases.local.write { db in
      _ = try Note.create(in: nil, body: "# Local", db: db)
    }
    let plan = try Export.plan(
      [.store(.iCloud, directory: "iCloud"), .store(.local, directory: "On This Mac")],
      databases: databases
    )
    #expect(paths(plan) == [
      "iCloud", "iCloud/Top.md", "iCloud/Work", "iCloud/Work/Plan.md",
      "iCloud/Work/Projects", "iCloud/Work/Projects/Breve.md",
      "On This Mac", "On This Mac/Local.md",
    ])
    #expect(plan.noteCount == 4)
  }

  @Test func duplicateNamesIgnoreCaseAndAvoidExistingFiles() throws {
    let databases = try BreveDatabases.inMemory()
    try databases.synced.write { db in
      try Note.create(in: nil, body: "# Tea", db: db)
      try Note.create(in: nil, body: "# tea", db: db)
      try Note.create(in: nil, body: "", db: db)
      try Folder.create(named: "attachments", in: nil, db: db)
    }
    let plan = try Export.plan([.store(.iCloud, directory: "")], databases: databases, existingNames: ["Tea.md"])
    #expect(Set(paths(plan)) == ["Untitled.md", "tea 2.md", "Tea 3.md", "attachments 2"])
  }

  @Test func selectionSkipsItemsInsideSelectedFolders() throws {
    let databases = try BreveDatabases.inMemory()
    var folderID: Folder.ID!
    var inside: Note.ID!
    var outside: Note.ID!
    try databases.synced.write { db in
      let folder = try Folder.create(named: "Work", in: nil, db: db)
      folderID = folder.id
      inside = try Note.create(in: folder.id, body: "# Inside", db: db).id
      outside = try Note.create(in: nil, body: "# Outside", db: db).id
    }
    let plan = try Export.plan(
      [.note(.iCloud, inside), .folder(.iCloud, folderID), .note(.iCloud, outside)],
      databases: databases
    )
    #expect(paths(plan) == ["Work", "Work/Inside.md", "Outside.md"])
  }

  @Test func tagsGoInFrontMatter() throws {
    let databases = try BreveDatabases.inMemory()
    try databases.synced.write { db in
      let note = try Note.create(in: nil, body: "# Tagged\nText", db: db)
      try Note.addTag(named: "work", to: note.id, db: db)
      try Note.addTag(named: "Ideas", to: note.id, db: db)
    }
    let plan = try Export.plan([.store(.iCloud, directory: "")], databases: databases)
    #expect(notes(plan)["Tagged.md"] == "---\ntags: [Ideas, work]\n---\n# Tagged\nText")
  }

  @Test func attachmentLinksBecomeRelativeFiles() throws {
    let databases = try BreveDatabases.inMemory()
    let missing = UUID()
    var image: BreveCore.Attachment!
    var other: BreveCore.Attachment!
    try databases.local.write { db in
      let note = try Note.create(in: nil, body: "", db: db)
      other = try Attachment.add(PreparedAttachment(data: Data("pdf".utf8), filename: "My File.pdf", uti: "com.adobe.pdf"), to: note.id, db: db)
    }
    try databases.synced.write { db in
      let folder = try Folder.create(named: "Trip", in: nil, db: db)
      let note = try Note.create(in: folder.id, body: "", db: db)
      image = try Attachment.add(PreparedAttachment(data: Data("png".utf8), filename: "photo (1).png", uti: "public.png"), to: note.id, db: db)
      let body = "# Trip\n\(image.markdownLink)\n\(other.markdownLink)\n[x](breve-attachment://\(missing.uuidString))"
      try Note.find(note.id).update { $0.body = body; $0.title = "Trip" }.execute(db)
      // A second note in the same folder links the same image: it's written once.
      try Note.create(in: folder.id, body: "# Again\n\(image.markdownLink)", db: db)
    }
    let plan = try Export.plan([.store(.iCloud, directory: "")], databases: databases)
    #expect(notes(plan)["Trip/Trip.md"]
      == "# Trip\n![photo (1).png](attachments/photo%20%281%29.png)\n[My File.pdf](attachments/My%20File.pdf)\n[x](breve-attachment://\(missing.uuidString))")
    #expect(notes(plan)["Trip/Again.md"] == "# Again\n![photo (1).png](attachments/photo%20%281%29.png)")
    #expect(plan.attachmentCount == 2)
    #expect(plan.unresolvedLinkCount == 1)
    #expect(plan.entries.contains(Export.Entry(path: "Trip/attachments/My File.pdf", kind: .attachment(.local, other.id))))
  }

  @Test func writesFilesWithDates() throws {
    let databases = try BreveDatabases.inMemory()
    try databases.synced.write { db in
      let note = try Note.create(in: nil, body: "# Hello", now: created, modifiedAt: modified, db: db)
      let attachment = try Attachment.add(PreparedAttachment(data: Data("png".utf8), filename: "a.png", uti: "public.png"), to: note.id, db: db)
      try Note.find(note.id).update { $0.body = "# Hello\n\(attachment.markdownLink)" }.execute(db)
    }
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let plan = try Export.plan([.store(.iCloud, directory: "iCloud")], databases: databases)
    var reports: [Int] = []
    try Export.write(plan, to: folder, databases: databases) { done, _ in reports.append(done) }
    #expect(reports == [1, 2])

    let noteURL = folder.appending(path: "iCloud/Hello.md")
    #expect(try String(contentsOf: noteURL, encoding: .utf8) == "# Hello\n![a.png](attachments/a.png)")
    let attributes = try FileManager.default.attributesOfItem(atPath: noteURL.path(percentEncoded: false))
    #expect(attributes[.modificationDate] as? Date == modified)
    #expect(attributes[.creationDate] as? Date == created)
    #expect(try Data(contentsOf: folder.appending(path: "iCloud/attachments/a.png")) == Data("png".utf8))
  }

  @Test func folderNamesAreUnique() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 15, minute: 30))!
    #expect(Export.folderName("Breve Export", now: now) == "Breve Export 2026-12-26 1530")
    #expect(Export.folderName("Breve Export", now: now, existing: ["breve export 2026-12-26 1530"]) == "Breve Export 2026-12-26 1530 2")
  }
}

@Suite struct BackUpNowTests {
  @Test func backUpNowCopiesBothDatabases() throws {
    let databases = try BreveDatabases.inMemory()
    try databases.synced.write { db in _ = try Note.create(in: nil, body: "# Synced", db: db) }
    try databases.local.write { db in _ = try Note.create(in: nil, body: "# Local", db: db) }
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let first = try Backup.now(databases, to: folder)
    let second = try Backup.now(databases, to: folder)
    #expect(first != second)
    for (file, title) in [("synced.sqlite", "Synced"), ("local.sqlite", "Local")] {
      let copy = try DatabaseQueue(path: first.appending(path: file).path(percentEncoded: false))
      #expect(try copy.read { try Note.select(\.title).fetchAll($0) } == [title])
    }
  }

  @Test func pruneKeepsTheNewestOfEachKind() throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var names: [String] = ["synced-before-sync-2026-01-01T000000.sqlite", "notes.txt"]
    for day in 1...12 {
      names.append(String(format: "synced-before-update-2026-02-%02dT120000.sqlite", day))
    }
    names.append("synced-before-update-2026-02-12T120000-2.sqlite")
    for name in names {
      FileManager.default.createFile(atPath: folder.appending(path: name).path(percentEncoded: false), contents: Data())
    }
    try Backup.prune(folder, keep: 10)
    let left = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
    #expect(left.count == 12)
    #expect(left.contains("synced-before-sync-2026-01-01T000000.sqlite"))
    #expect(left.contains("notes.txt"))
    #expect(left.contains("synced-before-update-2026-02-12T120000-2.sqlite"))
    #expect(!left.contains("synced-before-update-2026-02-03T120000.sqlite"))
    #expect(left.contains("synced-before-update-2026-02-04T120000.sqlite"))
  }
}
