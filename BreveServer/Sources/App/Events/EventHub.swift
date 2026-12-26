import BreveSyncAPI
import Foundation
import Vapor

/// The open `/v1/events` WebSockets, and broadcasting to them.
///
/// An actor, because connections come and go on different event loops while pushes broadcast:
/// the actor serialises access to the set of sockets.
actor EventHub {
  private var sockets: [UUID: WebSocket] = [:]

  var connectionCount: Int { sockets.count }

  /// Tracks `socket` until it closes.
  func add(_ socket: WebSocket) {
    let id = UUID()
    sockets[id] = socket
    socket.onClose.whenComplete { _ in
      Task { await self.remove(id) }
    }
  }

  private func remove(_ id: UUID) {
    sockets[id] = nil
  }

  /// Sends `event` to every connection. A socket that fails to send is dropped; its device
  /// pulls when it reconnects.
  func broadcast(_ event: ServerEvent) async {
    guard let data = try? SyncAPI.makeEncoder().encode(event), let text = String(data: data, encoding: .utf8) else { return }
    for (id, socket) in sockets {
      do {
        try await socket.send(text)
      } catch {
        sockets[id] = nil
      }
    }
  }
}

extension Application {
  private struct EventHubKey: StorageKey {
    typealias Value = EventHub
  }

  /// The event hub, set up in `configure`.
  var events: EventHub {
    get {
      guard let hub = storage[EventHubKey.self] else { fatalError("configure(_:) didn't set up the event hub") }
      return hub
    }
    set { storage[EventHubKey.self] = newValue }
  }
}
