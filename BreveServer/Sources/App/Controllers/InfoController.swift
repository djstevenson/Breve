import BreveSyncAPI
import SQLKit
import Vapor

/// `GET /v1/info`: what the app checks when it connects.
///
/// A `RouteCollection` groups related routes; `boot` registers them on the group it's given
/// (here `/v1`, behind the device guard).
struct InfoController: RouteCollection {
  func boot(routes: any RoutesBuilder) throws {
    routes.get("info", use: info)
  }

  @Sendable
  func info(request: Request) async throws -> InfoResponse {
    let device = try request.device
    guard let state = try await ServerState.find(1, on: request.db) else {
      throw Abort(.internalServerError, reason: "The server's state is missing; run migrate.")
    }
    return InfoResponse(
      serverVersion: serverVersion,
      serverID: state.serverID,
      latestSeq: try await ChangeSequence.latest(on: request.db as! any SQLDatabase),
      deviceID: try device.requireID(),
      deviceName: device.name
    )
  }
}

enum ChangeSequence {
  /// The highest seq handed out so far (0 before the first write).
  static func latest(on sql: any SQLDatabase) async throws -> Int64 {
    struct Row: Decodable {
      var last_value: Int64
      var is_called: Bool
    }
    guard let row = try await sql.raw("SELECT last_value, is_called FROM change_seq").first(decoding: Row.self) else {
      return 0
    }
    return row.is_called ? row.last_value : 0
  }
}
