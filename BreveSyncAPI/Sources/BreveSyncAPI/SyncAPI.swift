import Foundation

/// Constants and coding shared by the app and the server.
public enum SyncAPI {
  /// The protocol version, also the path prefix (`/v1`).
  public static let version = 1

  /// The server's endpoints. See SYNC-API.md.
  public enum Endpoint: Hashable, Sendable {
    /// `GET`: server and API version, latest seq, this device.
    case info
    /// `GET ?after=&limit=` to pull; `POST` to push.
    case changes
    /// `GET ?limit=&page=`: every live record, parents first, for a first sync.
    case snapshot
    /// `PUT`, `HEAD`, `GET`: an attachment's bytes, by SHA-256.
    case blob(sha256: String)
    /// WebSocket: "changed" events.
    case events

    /// Path components after the host, e.g. `["v1", "blobs", "<sha256>"]`.
    public var components: [String] {
      let prefix = "v\(SyncAPI.version)"
      return switch self {
      case .info: [prefix, "info"]
      case .changes: [prefix, "changes"]
      case .snapshot: [prefix, "snapshot"]
      case .blob(let sha256): [prefix, "blobs", sha256]
      case .events: [prefix, "events"]
      }
    }

    /// The path, e.g. `/v1/changes`.
    public var path: String { "/" + components.joined(separator: "/") }
  }

  /// Query parameter names.
  public enum Query {
    public static let after = "after"
    public static let limit = "limit"
    public static let page = "page"
  }

  /// Records per pull or snapshot page when the request doesn't say.
  public static let defaultPageSize = 1000
  /// The most records a pull or snapshot page returns.
  public static let maximumPageSize = 5000
  /// The most records in one push.
  public static let maximumPushSize = 1000
  /// The largest blob the server accepts, the same as the app's attachment limit (50 MB).
  public static let maximumBlobSize = 50 * 1024 * 1024
  /// How long the server keeps tombstones. A device further behind gets 410 Gone and takes a
  /// fresh snapshot.
  public static let tombstoneRetentionDays = 180

  // MARK: JSON

  // Dates are ISO 8601 in UTC with milliseconds: `2026-12-27T10:15:02.123Z`. The milliseconds
  // are handled as integers here: Foundation's fractional-second format truncates, so a date
  // drifts a millisecond each time it's formatted and parsed again.
  private static let wholeSeconds = Date.ISO8601FormatStyle()

  /// A JSON encoder for request and response bodies.
  public static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(format(date))
    }
    return encoder
  }

  /// A JSON decoder for request and response bodies. Also accepts dates without milliseconds.
  public static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let text = try container.decode(String.self)
      guard let date = parse(text) else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(text)")
      }
      return date
    }
    return decoder
  }

  /// `date` as it comes back from JSON: rounded to the millisecond. Stamp `changedAt` (and
  /// other dates) with this, so a record compares equal after a round trip.
  public static func normalized(_ date: Date) -> Date {
    fromMilliseconds(milliseconds(date))
  }

  /// `2026-12-27T10:15:02.123Z`.
  static func format(_ date: Date) -> String {
    let ms = milliseconds(date)
    let (seconds, fraction) = floorDivision(ms, 1000)
    let whole = Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(wholeSeconds)
    // `whole` ends in "Z"; put the milliseconds before it.
    let digits = String(fraction)
    return whole.dropLast() + "." + String(repeating: "0", count: 3 - digits.count) + digits + "Z"
  }

  /// Parses `…:02.123Z` or `…:02Z` (extra fraction digits are ignored).
  static func parse(_ text: String) -> Date? {
    guard text.hasSuffix("Z") else { return nil }
    var whole = String(text.dropLast())
    var fraction = 0
    if let dot = whole.firstIndex(of: ".") {
      let digits = whole[whole.index(after: dot)...]
      guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
      let padded = (digits + "000").prefix(3)
      fraction = Int(padded) ?? 0
      whole = String(whole[..<dot])
    }
    guard let seconds = try? wholeSeconds.parse(whole + "Z") else { return nil }
    return fromMilliseconds(Int64(seconds.timeIntervalSince1970) * 1000 + Int64(fraction))
  }

  private static func milliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded())
  }

  private static func fromMilliseconds(_ milliseconds: Int64) -> Date {
    Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
  }

  /// Quotient and remainder rounding down, so dates before 1970 work too.
  private static func floorDivision(_ a: Int64, _ b: Int64) -> (Int64, Int64) {
    let remainder = ((a % b) + b) % b
    return ((a - remainder) / b, remainder)
  }
}
