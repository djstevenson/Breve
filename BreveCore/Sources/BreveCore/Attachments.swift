import Foundation
import ImageIO
import SQLiteData
import UniformTypeIdentifiers

// Files attached to notes. The Markdown links to them as `![name](breve-attachment://<id>)`
// (images) or `[name](breve-attachment://<id>)` (other files). Attachments are looked up by ID,
// and live as long as their note: removing a link from the text keeps the attachment, so undo
// and old revisions still show it.

/// Why a file can't be attached.
public enum AttachmentError: Error, Equatable, Sendable {
  /// Larger than `Attachment.maximumBytes`, even after downscaling.
  case tooLarge(bytes: Int)
}

/// Width and height in pixels.
public struct PixelSize: Hashable, Sendable {
  public var width: Int
  public var height: Int

  public init(width: Int, height: Int) {
    self.width = width
    self.height = height
  }
}

/// A file ready to attach: possibly downscaled, with its type worked out.
public struct PreparedAttachment: Hashable, Sendable {
  /// How an image was made smaller, so the UI can say so.
  public struct Resize: Hashable, Sendable {
    public var originalSize: PixelSize
    public var newSize: PixelSize
    public var originalBytes: Int
    public var newBytes: Int
  }

  public var data: Data
  public var filename: String
  public var uti: String
  /// Set when an image was downscaled (or re-encoded) before storing.
  public var resize: Resize?

  public init(data: Data, filename: String, uti: String, resize: Resize? = nil) {
    self.data = data
    self.filename = filename
    self.uti = uti
    self.resize = resize
  }
}

extension Attachment {
  /// The largest file that can be attached, after downscaling.
  public static let maximumBytes = 50 * 1024 * 1024
  /// Images whose longer side is bigger than this are downscaled to it.
  public static let maximumImageDimension = 2000
  /// URL scheme of attachment links.
  public static let scheme = "breve-attachment"

  /// Image formats stored as they are when they're small enough; WebKit shows them all.
  private static let keptImageTypes: [UTType] = [.png, .jpeg, .gif, .heic, .webP]

  /// Works out a file's type and downscales large images: an image whose longer side is over
  /// `maximumImageDimension` pixels is resized to it (keeping its orientation) and stored as JPEG,
  /// or PNG if it has transparency. Image formats WebKit may not show (TIFF, BMP…) are converted
  /// the same way. GIFs are kept as they are, so animations survive.
  ///
  /// - Parameter uti: The file's type, if known; otherwise it's guessed from `filename`.
  /// - Throws: `AttachmentError.tooLarge` if the result is over `maximumBytes`.
  public static func prepare(data: Data, filename: String, uti: String? = nil) throws -> PreparedAttachment {
    let type = uti.flatMap(UTType.init) ?? UTType(filenameExtension: (filename as NSString).pathExtension) ?? .data
    var prepared = PreparedAttachment(data: data, filename: filename, uti: type.identifier, resize: nil)
    if type.conforms(to: .image), !type.conforms(to: .gif), let converted = downscaled(data, type: type, filename: filename) {
      prepared = converted
    }
    guard prepared.data.count <= maximumBytes else { throw AttachmentError.tooLarge(bytes: prepared.data.count) }
    return prepared
  }

  /// The image resized and re-encoded, or `nil` to keep it as it is (or if it can't be read).
  private static func downscaled(_ data: Data, type: UTType, filename: String) -> PreparedAttachment? {
    guard
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    let tooBig = Swift.max(width, height) > maximumImageDimension
    let keepable = keptImageTypes.contains { type.conforms(to: $0) }
    guard tooBig || !keepable else { return nil }

    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: Swift.min(Swift.max(width, height), maximumImageDimension),
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    let outputType: UTType = hasAlpha ? .png : .jpeg
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, outputType.identifier as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }

    let base = (filename as NSString).deletingPathExtension
    let ext = outputType.preferredFilenameExtension ?? "img"
    return PreparedAttachment(
      data: output as Data,
      filename: "\(base.isEmpty ? "image" : base).\(ext)",
      uti: outputType.identifier,
      resize: .init(
        originalSize: PixelSize(width: width, height: height),
        newSize: PixelSize(width: image.width, height: image.height),
        originalBytes: data.count,
        newBytes: output.length
      )
    )
  }

  /// An attachment of a note made from a prepared file, with a new ID.
  init(prepared: PreparedAttachment, noteID: Note.ID, now: Date) {
    self.init(
      id: UUID(),
      noteID: noteID,
      filename: prepared.filename,
      uti: prepared.uti,
      data: prepared.data,
      createdAt: now
    )
  }

  /// Stores a prepared file as an attachment of a note.
  @discardableResult
  public static func add(
    _ prepared: PreparedAttachment,
    to noteID: Note.ID,
    id: UUID = UUID(),
    now: Date = Date(),
    db: Database
  ) throws -> Attachment {
    let attachment = Attachment(
      id: id,
      noteID: noteID,
      filename: prepared.filename,
      uti: prepared.uti,
      data: prepared.data,
      createdAt: now
    )
    try Attachment.insert { attachment }.execute(db)
    return attachment
  }

  /// Whether this is an image (shown inline) rather than a file (shown as a link).
  public var isImage: Bool {
    UTType(uti)?.conforms(to: .image) ?? false
  }

  /// The attachment's URL: `breve-attachment://<id>`.
  public var url: String { "\(Self.scheme)://\(id.uuidString)" }

  /// The Markdown that shows this attachment: `![name](url)` for images, `[name](url)` otherwise.
  public var markdownLink: String {
    let name = filename
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "[", with: "\\[")
      .replacingOccurrences(of: "]", with: "\\]")
    return "\(isImage ? "!" : "")[\(name)](\(url))"
  }

  /// IDs of the attachments `markdown` links to, in order, without repeats.
  public static func ids(in markdown: String) -> [Attachment.ID] {
    var seen: Set<Attachment.ID> = []
    return markdown
      .matches(of: /breve-attachment:\/\/([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})/)
      .compactMap { UUID(uuidString: String($0.output.1)) }
      .filter { seen.insert($0).inserted }
  }

  /// Copies the attachments `markdown` links to (those in this store) to `noteID`, with new IDs,
  /// and returns `markdown` with its links pointing at the copies.
  static func copyLinked(in markdown: String, to noteID: Note.ID, now: Date, db: Database) throws -> String {
    var text = markdown
    let ids = ids(in: markdown)
    guard !ids.isEmpty else { return text }
    for original in try Attachment.where { $0.id.in(ids) }.fetchAll(db) {
      let copy = Attachment(
        id: UUID(),
        noteID: noteID,
        filename: original.filename,
        uti: original.uti,
        data: original.data,
        createdAt: now
      )
      try Attachment.insert { copy }.execute(db)
      text = text.replacingOccurrences(of: original.url, with: copy.url, options: .caseInsensitive)
    }
    return text
  }
}
