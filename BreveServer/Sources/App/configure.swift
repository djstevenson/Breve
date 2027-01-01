import BreveSyncAPI
import Fluent
import FluentPostgresDriver
import Vapor

/// The server's version, reported by `/v1/info`.
public let serverVersion = "0.1.0"

/// Sets up the application: database, migrations, JSON, compression, errors, commands and
/// routes. Called by the `breve-server` entry point and by every test.
///
/// Settings come from the environment (Vapor also reads a `.env` file in the working
/// directory):
/// - `DATABASE_URL`: e.g. `postgres://breve:breve@localhost:5433/breve?sslmode=disable`.
///   Defaults to the docker-compose database: `breve`, or `breve_test` when testing.
/// - `BLOB_DIRECTORY`: where attachment bytes are kept. Defaults to `./blobs` (a fresh
///   temporary directory when testing).
public func configure(_ app: Application) async throws {
  // MARK: Database
  let defaultDatabase = app.environment == .testing ? "breve_test" : "breve"
  let url = Environment.get("DATABASE_URL")
    ?? "postgres://breve:breve@localhost:5433/\(defaultDatabase)?sslmode=disable"
  // Fluent talks to databases through drivers; `.psql` is the ID we use to refer to this one.
  try app.databases.use(.postgres(configuration: SQLPostgresConfiguration(url: url)), as: .psql)

  // Migrations run in order with `breve-server migrate` (or `autoMigrate()` in tests). Fluent
  // records which have run in its own `_fluent_migrations` table.
  app.migrations.add(CreateChangeSequence())
  app.migrations.add(CreateServerState())
  app.migrations.add(CreateDevices())
  app.migrations.add(CreateRecordTables())
  app.migrations.add(AddServerID())

  // MARK: Blobs
  let blobDirectory: URL
  if let path = Environment.get("BLOB_DIRECTORY") {
    blobDirectory = URL(filePath: path, directoryHint: .isDirectory)
  } else if app.environment == .testing {
    blobDirectory = URL.temporaryDirectory.appending(path: "breve-blobs-\(UUID().uuidString)", directoryHint: .isDirectory)
  } else {
    blobDirectory = URL(filePath: app.directory.workingDirectory, directoryHint: .isDirectory).appending(path: "blobs", directoryHint: .isDirectory)
  }
  try FileManager.default.createDirectory(at: blobDirectory, withIntermediateDirectories: true)
  app.blobs = BlobStore(directory: blobDirectory)
  app.events = EventHub()

  // MARK: HTTP
  // Use the shared coders everywhere, so dates have exact milliseconds (see BreveSyncAPI).
  ContentConfiguration.global.use(encoder: SyncAPI.makeEncoder(), for: .json)
  ContentConfiguration.global.use(decoder: SyncAPI.makeDecoder(), for: .json)
  app.http.server.configuration.responseCompression = .enabled
  app.http.server.configuration.requestDecompression = .enabled

  // Middleware wraps every request, outermost first. Replace Vapor's default error middleware
  // with one that answers `{ "reason": … }`, the shape SYNC-API.md promises. Replacing the
  // defaults also drops Vapor's request logging, so ours goes outermost.
  app.middleware = Middlewares()
  app.middleware.use(RequestLogMiddleware())
  app.middleware.use(SyncErrorMiddleware(environment: app.environment))

  // MARK: Commands
  app.asyncCommands.use(DevicesCommand(), as: "devices")
  app.asyncCommands.use(PurgeTombstonesCommand(), as: "purge-tombstones")

  try routes(app)
}

/// The API's routes. Everything under `/v1` needs a device token.
func routes(_ app: Application) throws {
  let v1 = app.grouped(.constant("v\(SyncAPI.version)"))
    // The authenticator logs the device in if the bearer token is valid; the guard then
    // refuses requests where nobody logged in.
    .grouped(DeviceAuthenticator(), Device.guardMiddleware(throwing: Abort(.unauthorized, reason: "Unknown or revoked device token.")))
  try v1.register(collection: InfoController())
  try v1.register(collection: ChangesController())
  try v1.register(collection: BlobController())
  try v1.register(collection: EventsController())
}
