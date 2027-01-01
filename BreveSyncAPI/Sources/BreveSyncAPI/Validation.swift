import Foundation

/// Why a record can't be pushed.
public enum ValidationError: Error, Hashable, Sendable, CustomStringConvertible {
  /// Pushed records don't carry a seq; the server assigns it.
  case hasSeq
  /// A folder can't be its own parent.
  case ownParent
  /// An attachment's `sha256` must be 64 lowercase hex characters.
  case badSHA256(String)
  /// An attachment's size can't be negative.
  case negativeSize(Int64)

  public var description: String {
    switch self {
    case .hasSeq: "A pushed record must not have a seq."
    case .ownParent: "A folder can't be its own parent."
    case .badSHA256(let value): "Not a SHA-256 (64 lowercase hex characters): \(value)"
    case .negativeSize(let size): "Negative attachment size: \(size)"
    }
  }
}

extension SyncRecord {
  /// Checks what the server requires of a pushed record. (A record's kind always matches its
  /// payload, and a tombstone never has one, by construction.)
  public func validateForPush() throws(ValidationError) {
    guard seq == nil else { throw .hasSeq }
    switch payload {
    case .folder(let folder):
      if folder.parentID == id { throw .ownParent }
    case .attachment(let attachment):
      guard Self.isSHA256(attachment.sha256) else { throw .badSHA256(attachment.sha256) }
      guard attachment.size >= 0 else { throw .negativeSize(attachment.size) }
    default:
      break
    }
  }

  /// Whether `text` is 64 lowercase hex characters.
  public static func isSHA256(_ text: String) -> Bool {
    text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
  }
}
