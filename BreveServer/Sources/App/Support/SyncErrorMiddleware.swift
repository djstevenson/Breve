import BreveSyncAPI
import Vapor

// Let the shared wire types be request and response bodies. `Content` is Vapor's protocol
// for Codable types that can be encoded into responses and decoded from requests.
extension InfoResponse: @retroactive Content {}
extension ChangesResponse: @retroactive Content {}
extension SnapshotResponse: @retroactive Content {}
extension PushRequest: @retroactive Content {}
extension PushResponse: @retroactive Content {}
extension ErrorResponse: @retroactive Content {}

/// Turns any error into a JSON `ErrorResponse` with the right status. Vapor's own
/// `ErrorMiddleware` uses `{ "error": true, "reason": … }`; SYNC-API.md promises
/// `{ "reason": … }`.
struct SyncErrorMiddleware: AsyncMiddleware {
  let environment: Environment

  func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
    do {
      return try await next.respond(to: request)
    } catch {
      let status: HTTPResponseStatus
      let reason: String
      var headers: HTTPHeaders = [:]
      if let abort = error as? any AbortError {
        status = abort.status
        reason = abort.reason
        headers = abort.headers
      } else {
        status = .internalServerError
        // Don't leak internals outside development.
        reason = environment.isRelease ? "Something went wrong." : String(describing: error)
        request.logger.report(error: error)
      }
      let response = Response(status: status, headers: headers)
      try response.content.encode(ErrorResponse(reason: reason))
      return response
    }
  }
}
