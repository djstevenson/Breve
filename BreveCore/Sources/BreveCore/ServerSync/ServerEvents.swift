import BreveSyncAPI
import Foundation
import Synchronization

/// The Breve server's `/v1/events` WebSocket: it says when there are changes to pull.
///
/// `messages()` connects, and reconnects whenever the connection drops (waiting 1 s, then
/// longer, up to a minute), until the stream is cancelled. Each new connection is announced
/// with `.connected`: anything that changed while disconnected wasn't announced, so that's a
/// good moment to sync.
///
/// To stop listening, cancel the task that iterates the stream. (Just dropping the iterator
/// doesn't end it: the reconnecting task keeps the stream alive.)
public struct ServerEvents: Sendable {
  public enum Message: Hashable, Sendable {
    case connected
    case event(ServerEvent)
  }

  let baseURL: URL
  let token: String
  let session: URLSession

  public init(baseURL: URL, token: String, session: URLSession = .shared) {
    self.baseURL = baseURL
    self.token = token
    self.session = session
  }

  /// `ws://…/v1/events` (or `wss://` for `https://`).
  var url: URL {
    var components = URLComponents(url: SyncAPI.Endpoint.events.components.reduce(baseURL) { $0.appending(component: $1) }, resolvingAgainstBaseURL: false)!
    components.scheme = components.scheme == "https" ? "wss" : "ws"
    return components.url!
  }

  public func messages() -> AsyncStream<Message> {
    AsyncStream { continuation in
      let task = Task {
        var delay = Duration.seconds(1)
        while !Task.isCancelled {
          var connected = false
          try? await listen(continuation) { connected = true }
          // After a connection that worked, start the waits again from 1 s.
          if connected { delay = .seconds(1) }
          try? await Task.sleep(for: delay)
          delay = min(delay * 2, .seconds(60))
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  /// One connection, until it fails or the task is cancelled. Calls `onConnect` once it's open.
  private func listen(_ continuation: AsyncStream<Message>.Continuation, onConnect: () -> Void) async throws {
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let socket = session.webSocketTask(with: request)
    socket.resume()
    defer { socket.cancel(with: .goingAway, reason: nil) }
    try await withTaskCancellationHandler {
      // A ping is answered only once the connection is open (and the token accepted). The
      // handler can be called again later (with an error when the socket closes), so only its
      // first answer counts.
      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        let answered = Mutex(false)
        socket.sendPing { error in
          guard !answered.withLock({ let was = $0; $0 = true; return was }) else { return }
          if let error { done.resume(throwing: error) } else { done.resume() }
        }
      }
      onConnect()
      continuation.yield(.connected)
      let decoder = SyncAPI.makeDecoder()
      while true {
        let data: Data? =
          switch try await socket.receive() {
          case .string(let text): Data(text.utf8)
          case .data(let data): data
          @unknown default: nil
          }
        if let data, let event = try? decoder.decode(ServerEvent.self, from: data) {
          continuation.yield(.event(event))
        }
      }
    } onCancel: {
      socket.cancel(with: .goingAway, reason: nil)
    }
  }
}
