import BreveSyncAPI
import Fluent
import Foundation

/// What every record table has in common, so pull, push and snapshot can be written once
/// for all six kinds (see `RecordStore`).
///
/// Each model's own fields are optional columns, because a tombstone keeps only the metadata.
protocol RecordModel: Model where IDValue == UUID {
  static var kind: SyncRecord.Kind { get }

  init()

  var seq: Int64 { get set }
  var changedAt: Date { get set }
  var deleted: Bool { get set }
  var deviceID: UUID { get set }
  var storedAt: Date { get set }

  /// The kind's fields as a payload (for live rows).
  var payload: SyncRecord.Payload? { get }
  /// Sets the kind's fields from a payload, or clears them all for a tombstone.
  func setFields(from payload: SyncRecord.Payload?)
}

extension RecordModel {
  /// The row as a wire record. Dates are rounded to the millisecond: Postgres keeps
  /// microseconds, and records must compare equal to the ones the device sent.
  var syncRecord: SyncRecord {
    let changedAt = SyncAPI.normalized(changedAt)
    guard !deleted, let payload, let id else {
      return .tombstone(kind: Self.kind, id: id ?? UUID(), seq: seq, changedAt: changedAt)
    }
    return SyncRecord(id: id, seq: seq, changedAt: changedAt, payload: payload)
  }

  /// Overwrites the row with `record` (a new version), stamped with `seq`.
  func update(from record: SyncRecord, seq: Int64, device: UUID, now: Date) {
    if id == nil { id = record.id }
    self.seq = seq
    changedAt = record.changedAt
    deleted = record.deleted
    deviceID = device
    storedAt = now
    setFields(from: record.payload)
  }
}

extension QueryBuilder {
  /// Filters on a column by name. Generic code over `RecordModel` can't use key paths like
  /// `\.$seq` (a protocol can't require a `$` property), but every record table has the same
  /// metadata columns.
  func filter(column: FieldKey, _ method: DatabaseQuery.Filter.Method, _ value: some Encodable & Sendable) -> Self {
    filter(.extendedPath([column], schema: Model.schemaOrAlias, space: Model.spaceIfNotAliased), method, .bind(value))
  }
}

private func ms(_ date: Date?) -> Date? { date.map(SyncAPI.normalized) }
private func ms(_ date: Date) -> Date { SyncAPI.normalized(date) }

// MARK: - The six kinds

// Each model maps its columns to and from its BreveSyncAPI payload struct. The metadata
// columns are the same in every table (see `CreateRecordTables`).

final class FolderRow: RecordModel, @unchecked Sendable {
  static let schema = "folders"
  static let kind = SyncRecord.Kind.folder

  @ID(key: .id) var id: UUID?
  @Field(key: "seq") var seq: Int64
  @Field(key: "changed_at") var changedAt: Date
  @Field(key: "deleted") var deleted: Bool
  @Field(key: "device_id") var deviceID: UUID
  @Field(key: "stored_at") var storedAt: Date

  @OptionalField(key: "parent_id") var parentID: UUID?
  @OptionalField(key: "name") var name: String?

  init() {}

  var payload: SyncRecord.Payload? {
    .folder(.init(parentID: parentID, name: name ?? ""))
  }

  func setFields(from payload: SyncRecord.Payload?) {
    guard case .folder(let folder) = payload else {
      (parentID, name) = (nil, nil)
      return
    }
    (parentID, name) = (folder.parentID, folder.name)
  }
}

final class TagRow: RecordModel, @unchecked Sendable {
  static let schema = "tags"
  static let kind = SyncRecord.Kind.tag

  @ID(key: .id) var id: UUID?
  @Field(key: "seq") var seq: Int64
  @Field(key: "changed_at") var changedAt: Date
  @Field(key: "deleted") var deleted: Bool
  @Field(key: "device_id") var deviceID: UUID
  @Field(key: "stored_at") var storedAt: Date

  @OptionalField(key: "name") var name: String?

  init() {}

  var payload: SyncRecord.Payload? {
    .tag(.init(name: name ?? ""))
  }

  func setFields(from payload: SyncRecord.Payload?) {
    guard case .tag(let tag) = payload else {
      name = nil
      return
    }
    name = tag.name
  }
}

final class NoteRow: RecordModel, @unchecked Sendable {
  static let schema = "notes"
  static let kind = SyncRecord.Kind.note

  @ID(key: .id) var id: UUID?
  @Field(key: "seq") var seq: Int64
  @Field(key: "changed_at") var changedAt: Date
  @Field(key: "deleted") var deleted: Bool
  @Field(key: "device_id") var deviceID: UUID
  @Field(key: "stored_at") var storedAt: Date

  @OptionalField(key: "folder_id") var folderID: UUID?
  @OptionalField(key: "body") var body: String?
  @OptionalField(key: "created_at") var createdAt: Date?
  @OptionalField(key: "modified_at") var modifiedAt: Date?
  @OptionalField(key: "is_trashed") var isTrashed: Bool?
  @OptionalField(key: "trashed_at") var trashedAt: Date?

  init() {}

  var payload: SyncRecord.Payload? {
    let created = ms(createdAt ?? changedAt)
    return .note(.init(
      folderID: folderID,
      body: body ?? "",
      createdAt: created,
      modifiedAt: ms(modifiedAt) ?? created,
      isTrashed: isTrashed ?? false,
      trashedAt: ms(trashedAt)
    ))
  }

  func setFields(from payload: SyncRecord.Payload?) {
    guard case .note(let note) = payload else {
      (folderID, body, createdAt, modifiedAt, isTrashed, trashedAt) = (nil, nil, nil, nil, nil, nil)
      return
    }
    (folderID, body, createdAt, modifiedAt, isTrashed, trashedAt) =
      (note.folderID, note.body, note.createdAt, note.modifiedAt, note.isTrashed, note.trashedAt)
  }
}

final class NoteTagRow: RecordModel, @unchecked Sendable {
  static let schema = "note_tags"
  static let kind = SyncRecord.Kind.noteTag

  @ID(key: .id) var id: UUID?
  @Field(key: "seq") var seq: Int64
  @Field(key: "changed_at") var changedAt: Date
  @Field(key: "deleted") var deleted: Bool
  @Field(key: "device_id") var deviceID: UUID
  @Field(key: "stored_at") var storedAt: Date

  @OptionalField(key: "note_id") var noteID: UUID?
  @OptionalField(key: "tag_id") var tagID: UUID?

  init() {}

  var payload: SyncRecord.Payload? {
    guard let noteID, let tagID else { return nil }
    return .noteTag(.init(noteID: noteID, tagID: tagID))
  }

  func setFields(from payload: SyncRecord.Payload?) {
    guard case .noteTag(let link) = payload else {
      (noteID, tagID) = (nil, nil)
      return
    }
    (noteID, tagID) = (link.noteID, link.tagID)
  }
}

final class RevisionRow: RecordModel, @unchecked Sendable {
  static let schema = "revisions"
  static let kind = SyncRecord.Kind.revision

  @ID(key: .id) var id: UUID?
  @Field(key: "seq") var seq: Int64
  @Field(key: "changed_at") var changedAt: Date
  @Field(key: "deleted") var deleted: Bool
  @Field(key: "device_id") var deviceID: UUID
  @Field(key: "stored_at") var storedAt: Date

  @OptionalField(key: "note_id") var noteID: UUID?
  @OptionalField(key: "body") var body: String?
  @OptionalField(key: "created_at") var createdAt: Date?
  @OptionalField(key: "device_name") var deviceName: String?

  init() {}

  var payload: SyncRecord.Payload? {
    guard let noteID else { return nil }
    return .revision(.init(noteID: noteID, body: body ?? "", createdAt: ms(createdAt ?? changedAt), deviceName: deviceName ?? ""))
  }

  func setFields(from payload: SyncRecord.Payload?) {
    guard case .revision(let revision) = payload else {
      (noteID, body, createdAt, deviceName) = (nil, nil, nil, nil)
      return
    }
    (noteID, body, createdAt, deviceName) = (revision.noteID, revision.body, revision.createdAt, revision.deviceName)
  }
}

final class AttachmentRow: RecordModel, @unchecked Sendable {
  static let schema = "attachments"
  static let kind = SyncRecord.Kind.attachment

  @ID(key: .id) var id: UUID?
  @Field(key: "seq") var seq: Int64
  @Field(key: "changed_at") var changedAt: Date
  @Field(key: "deleted") var deleted: Bool
  @Field(key: "device_id") var deviceID: UUID
  @Field(key: "stored_at") var storedAt: Date

  @OptionalField(key: "note_id") var noteID: UUID?
  @OptionalField(key: "filename") var filename: String?
  @OptionalField(key: "uti") var uti: String?
  @OptionalField(key: "created_at") var createdAt: Date?
  @OptionalField(key: "sha256") var sha256: String?
  @OptionalField(key: "size") var size: Int64?

  init() {}

  var payload: SyncRecord.Payload? {
    guard let noteID, let sha256 else { return nil }
    return .attachment(.init(
      noteID: noteID, filename: filename ?? "", uti: uti ?? "", createdAt: ms(createdAt ?? changedAt),
      sha256: sha256, size: size ?? 0
    ))
  }

  func setFields(from payload: SyncRecord.Payload?) {
    guard case .attachment(let attachment) = payload else {
      (noteID, filename, uti, createdAt, sha256, size) = (nil, nil, nil, nil, nil, nil)
      return
    }
    (noteID, filename, uti, createdAt, sha256, size) =
      (attachment.noteID, attachment.filename, attachment.uti, attachment.createdAt, attachment.sha256, attachment.size)
  }
}

/// The model type for each kind, in kind order (parents first).
let recordModels: [any RecordModel.Type] = [
  FolderRow.self, TagRow.self, NoteRow.self, NoteTagRow.self, RevisionRow.self, AttachmentRow.self,
]

func recordModel(for kind: SyncRecord.Kind) -> any RecordModel.Type {
  switch kind {
  case .folder: FolderRow.self
  case .tag: TagRow.self
  case .note: NoteRow.self
  case .noteTag: NoteTagRow.self
  case .revision: RevisionRow.self
  case .attachment: AttachmentRow.self
  }
}
