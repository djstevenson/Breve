import Crypto
import Fluent
import Foundation
import Vapor

/// Device tokens: 32 random bytes as base64url. Only their SHA-256 is stored, so a copy of
/// the database can't be used to sign in.
enum DeviceToken {
  static func generate() -> String {
    var generator = SystemRandomNumberGenerator()
    let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    return Data(bytes).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// SHA-256 of the token, as lowercase hex.
  static func hash(_ token: String) -> String {
    SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

/// Logs in the device whose token is in `Authorization: Bearer <token>`. An authenticator
/// that finds nothing simply doesn't log anyone in; `Device.guardMiddleware()` then answers
/// 401.
struct DeviceAuthenticator: AsyncBearerAuthenticator {
  /// `last_seen_at` is only written when it's older than this, so requests don't all write.
  static let lastSeenInterval: TimeInterval = 60

  func authenticate(bearer: BearerAuthorization, for request: Request) async throws {
    guard let device = try await Device.query(on: request.db)
      .filter(\.$tokenHash == DeviceToken.hash(bearer.token))
      .filter(\.$revokedAt == nil)
      .first()
    else { return }
    let now = Date()
    if device.lastSeenAt.map({ now.timeIntervalSince($0) > Self.lastSeenInterval }) ?? true {
      device.lastSeenAt = now
      try await device.save(on: request.db)
    }
    request.auth.login(device)
  }
}

extension Request {
  /// The signed-in device. Only use behind `Device.guardMiddleware()`.
  var device: Device {
    get throws { try auth.require(Device.self) }
  }
}
