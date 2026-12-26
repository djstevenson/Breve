import App
import Logging
import Vapor

/// `breve-server serve | migrate | devices … | routes`. Vapor parses the command line;
/// `serve` is the default.
@main
enum Entrypoint {
  static func main() async throws {
    var env = try Environment.detect()
    try LoggingSystem.bootstrap(from: &env)
    let app = try await Application.make(env)
    do {
      try await configure(app)
      try await app.execute()
    } catch {
      app.logger.report(error: error)
      try? await app.asyncShutdown()
      throw error
    }
    try await app.asyncShutdown()
  }
}
