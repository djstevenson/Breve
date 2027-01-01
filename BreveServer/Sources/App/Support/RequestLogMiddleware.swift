import Vapor

/// Logs one line per request at `info`: method, path, status, time taken and the device (once
/// its token has been checked), e.g. `POST /v1/changes → 200 in 12 ms (Work Mac)`. Never the
/// token or the body.
///
/// It goes outermost, so errors have already been turned into responses by
/// `SyncErrorMiddleware` and the status logged is the one the client got. In production Vapor
/// logs only `notice` and above unless `LOG_LEVEL=info` is set.
struct RequestLogMiddleware: AsyncMiddleware {
  func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
    let start = ContinuousClock.now
    do {
      let response = try await next.respond(to: request)
      log(request, status: response.status, since: start)
      return response
    } catch {
      // Only if something below the error middleware itself threw.
      log(request, status: (error as? any AbortError)?.status ?? .internalServerError, since: start)
      throw error
    }
  }

  private func log(_ request: Request, status: HTTPResponseStatus, since start: ContinuousClock.Instant) {
    let elapsed = start.duration(to: .now)
    let milliseconds = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
    var line = "\(request.method) \(request.url.path) → \(status.code) in \(milliseconds) ms"
    if let device = request.auth.get(Device.self) {
      line += " (\(device.name))"
    }
    request.logger.info("\(line)")
  }
}
