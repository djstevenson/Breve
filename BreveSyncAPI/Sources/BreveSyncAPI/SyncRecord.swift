import Foundation

/// One synced row (a folder, note, revision, tag, note–tag link or attachment) as it travels
/// between the app and the server. See SYNC-API.md.
///
/// A live record has a payload; a tombstone (a deleted record) has only its kind, ID and
/// metadata. The kind always matches the payload, because it's taken from it.
public struct SyncRecord: Hashable, Sendable {
  public var id: UUID
  public let kind: Kind
  /// Set by the server when it accepts a write; nil in records being pushed.
  public var seq: Int64?
  /// When the change was made, by the device that made it. Newest wins in a conflict.
  /// Stamp it with `SyncAPI.normalized(_:)` so it survives JSON unchanged.
  public var changedAt: Date
  /// The record's fields; nil for a tombstone.
  public let payload: Payload?

  /// Whether this is a tombstone.
  public var deleted: Bool { payload == nil }

  /// A live record.
  public init(id: UUID, seq: Int64? = nil, changedAt: Date, payload: Payload) {
    self.id = id
    self.kind = payload.kind
    self.seq = seq
    self.changedAt = changedAt
    self.payload = payload
  }

  /// A deleted record.
  public static func tombstone(kind: Kind, id: UUID, seq: Int64? = nil, changedAt: Date) -> SyncRecord {
    SyncRecord(id: id, kind: kind, seq: seq, changedAt: changedAt, payload: nil)
  }

  private init(id: UUID, kind: Kind, seq: Int64?, changedAt: Date, payload: Payload?) {
    self.id = id
    self.kind = kind
    self.seq = seq
    self.changedAt = changedAt
    self.payload = payload
  }
}

// MARK: - Kinds and payloads

extension SyncRecord {
  /// The kinds of record. Declared parents first: a snapshot sends them in this order, and
  /// pushes go in this order, so a record's parents usually arrive before it.
  public enum Kind: String, Codable, CaseIterable, Sendable {
    case folder
    case tag
    case note
    case noteTag
    case revision
    case attachment
  }

  public enum Payload: Hashable, Sendable {
    case folder(Folder)
    case tag(Tag)
    case note(Note)
    case noteTag(NoteTag)
    case revision(Revision)
    case attachment(Attachment)

    public var kind: Kind {
      switch self {
      case .folder: .folder
      case .tag: .tag
      case .note: .note
      case .noteTag: .noteTag
      case .revision: .revision
      case .attachment: .attachment
      }
    }

    /// The records this one points to. A client keeps a record whose parent hasn't arrived
    /// (or was deleted) by applying its usual "missing parent" rules.
    public var references: [Reference] {
      switch self {
      case .folder(let folder): folder.parentID.map { [Reference(kind: .folder, id: $0)] } ?? []
      case .tag: []
      case .note(let note): note.folderID.map { [Reference(kind: .folder, id: $0)] } ?? []
      case .noteTag(let link): [Reference(kind: .note, id: link.noteID), Reference(kind: .tag, id: link.tagID)]
      case .revision(let revision): [Reference(kind: .note, id: revision.noteID)]
      case .attachment(let attachment): [Reference(kind: .note, id: attachment.noteID)]
      }
    }

    /// For an attachment, the blob that must be on the server before the record is pushed.
    public var attachmentBlob: String? {
      if case .attachment(let attachment) = self { attachment.sha256 } else { nil }
    }
  }

  /// A record another record points to.
  public struct Reference: Hashable, Sendable {
    public var kind: Kind
    public var id: UUID

    public init(kind: Kind, id: UUID) {
      self.kind = kind
      self.id = id
    }
  }

  public struct Folder: Codable, Hashable, Sendable {
    /// Nil at the top level of the store.
    public var parentID: UUID?
    public var name: String

    public init(parentID: UUID?, name: String) {
      self.parentID = parentID
      self.name = name
    }
  }

  public struct Tag: Codable, Hashable, Sendable {
    public var name: String

    public init(name: String) {
      self.name = name
    }
  }

  /// A note. Its title isn't sent: each side derives it from the body.
  public struct Note: Codable, Hashable, Sendable {
    /// Nil at the top level of the store.
    public var folderID: UUID?
    public var body: String
    public var createdAt: Date
    public var modifiedAt: Date
    public var isTrashed: Bool
    public var trashedAt: Date?

    public init(folderID: UUID?, body: String, createdAt: Date, modifiedAt: Date, isTrashed: Bool = false, trashedAt: Date? = nil) {
      self.folderID = folderID
      self.body = body
      self.createdAt = createdAt
      self.modifiedAt = modifiedAt
      self.isTrashed = isTrashed
      self.trashedAt = trashedAt
    }
  }

  public struct NoteTag: Codable, Hashable, Sendable {
    public var noteID: UUID
    public var tagID: UUID

    public init(noteID: UUID, tagID: UUID) {
      self.noteID = noteID
      self.tagID = tagID
    }
  }

  /// A saved version of a note. Revisions are only ever inserted.
  public struct Revision: Codable, Hashable, Sendable {
    public var noteID: UUID
    public var body: String
    public var createdAt: Date
    public var deviceName: String

    public init(noteID: UUID, body: String, createdAt: Date, deviceName: String) {
      self.noteID = noteID
      self.body = body
      self.createdAt = createdAt
      self.deviceName = deviceName
    }
  }

  /// An attachment's details. Its bytes travel separately, as a blob named by `sha256`.
  public struct Attachment: Codable, Hashable, Sendable {
    public var noteID: UUID
    public var filename: String
    public var uti: String
    public var createdAt: Date
    /// SHA-256 of the bytes: 64 lowercase hex characters.
    public var sha256: String
    /// Size of the bytes.
    public var size: Int64

    public init(noteID: UUID, filename: String, uti: String, createdAt: Date, sha256: String, size: Int64) {
      self.noteID = noteID
      self.filename = filename
      self.uti = uti
      self.createdAt = createdAt
      self.sha256 = sha256
      self.size = size
    }
  }
}

// MARK: - JSON

// `{ "id", "seq", "changedAt", "deleted", "kind": "note", "note": { … } }`: the payload sits
// under a key named after its kind, and a tombstone has no payload key.
extension SyncRecord: Codable {
  private enum CodingKeys: String, CodingKey {
    case id, seq, changedAt, deleted, kind
    case folder, tag, note, noteTag, revision, attachment

    init(_ kind: Kind) {
      // Every kind has a key of the same name.
      self.init(rawValue: kind.rawValue)!
    }
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let id = try container.decode(UUID.self, forKey: .id)
    let kind = try container.decode(Kind.self, forKey: .kind)
    let seq = try container.decodeIfPresent(Int64.self, forKey: .seq)
    let changedAt = try container.decode(Date.self, forKey: .changedAt)
    let deleted = try container.decode(Bool.self, forKey: .deleted)
    guard !deleted else {
      self.init(id: id, kind: kind, seq: seq, changedAt: changedAt, payload: nil)
      return
    }
    let key = CodingKeys(kind)
    let payload: Payload = switch kind {
    case .folder: .folder(try container.decode(Folder.self, forKey: key))
    case .tag: .tag(try container.decode(Tag.self, forKey: key))
    case .note: .note(try container.decode(Note.self, forKey: key))
    case .noteTag: .noteTag(try container.decode(NoteTag.self, forKey: key))
    case .revision: .revision(try container.decode(Revision.self, forKey: key))
    case .attachment: .attachment(try container.decode(Attachment.self, forKey: key))
    }
    self.init(id: id, kind: kind, seq: seq, changedAt: changedAt, payload: payload)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(kind, forKey: .kind)
    try container.encodeIfPresent(seq, forKey: .seq)
    try container.encode(changedAt, forKey: .changedAt)
    try container.encode(deleted, forKey: .deleted)
    let key = CodingKeys(kind)
    switch payload {
    case nil: break
    case .folder(let value): try container.encode(value, forKey: key)
    case .tag(let value): try container.encode(value, forKey: key)
    case .note(let value): try container.encode(value, forKey: key)
    case .noteTag(let value): try container.encode(value, forKey: key)
    case .revision(let value): try container.encode(value, forKey: key)
    case .attachment(let value): try container.encode(value, forKey: key)
    }
  }
}
