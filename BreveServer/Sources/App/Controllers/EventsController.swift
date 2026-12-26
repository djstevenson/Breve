import BreveSyncAPI
import NIOCore
import Vapor

/// `GET /v1/events`: a WebSocket on which the server says when there are changes to pull.
struct EventsController: RouteCollection {
  /// How often the server pings, so dead connections are noticed (and NAT mappings kept).
  static let pingInterval = TimeAmount.seconds(30)

  func boot(routes: any RoutesBuilder) throws {
    // The upgrade request passes through the same middleware as any other, so only a device
    // with a valid token gets a socket.
    routes.webSocket("events") { request, socket async in
      socket.pingInterval = Self.pingInterval
      // Devices only listen; anything they send is ignored.
      await request.application.events.add(socket)
    }
  }
}
