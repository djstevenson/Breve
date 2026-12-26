import Fluent
import Vapor

/// `breve-server devices add|list|revoke`: managing which devices may sync. There's no HTTP
/// API for this on purpose; you run it on the server.
///
/// A command group holds subcommands; each command declares its arguments in a `Signature`.
struct DevicesCommand: AsyncCommandGroup {
  var help: String { "Add, list and revoke the devices allowed to sync." }

  var commands: [String: any AnyAsyncCommand] {
    ["add": Add(), "list": List(), "revoke": Revoke()]
  }

  struct Add: AsyncCommand {
    struct Signature: CommandSignature {
      @Argument(name: "name", help: "A name for the device, e.g. \"Work Mac\".")
      var name: String
    }

    var help: String { "Adds a device and prints its token (shown only this once)." }

    func run(using context: CommandContext, signature: Signature) async throws {
      let (device, token) = try await DeviceAdmin.add(named: signature.name, on: context.application.db)
      context.console.print("Added “\(device.name)” (\(try device.requireID())).")
      context.console.print("Token (enter it in Breve; it isn't shown again):")
      context.console.print(token)
    }
  }

  struct List: AsyncCommand {
    struct Signature: CommandSignature {}

    var help: String { "Lists devices, including revoked ones." }

    func run(using context: CommandContext, signature: Signature) async throws {
      for device in try await DeviceAdmin.list(on: context.application.db) {
        var line = "\(try device.requireID())  \(device.name)"
        if let lastSeen = device.lastSeenAt { line += "  last seen \(lastSeen.formatted(.iso8601))" }
        if device.revokedAt != nil { line += "  (revoked)" }
        context.console.print(line)
      }
    }
  }

  struct Revoke: AsyncCommand {
    struct Signature: CommandSignature {
      @Argument(name: "id", help: "The device's ID, from `devices list`.")
      var id: String
    }

    var help: String { "Revokes a device's token. Its past changes stay." }

    func run(using context: CommandContext, signature: Signature) async throws {
      guard let id = UUID(uuidString: signature.id) else { throw Abort(.badRequest, reason: "Not a device ID: \(signature.id)") }
      let device = try await DeviceAdmin.revoke(id, on: context.application.db)
      context.console.print("Revoked “\(device.name)”.")
    }
  }
}

/// What the commands do, separately so tests can call it.
enum DeviceAdmin {
  /// Adds a device; returns it with its token (only the hash is stored).
  static func add(named name: String, on db: any Database) async throws -> (Device, String) {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw Abort(.badRequest, reason: "A device needs a name.") }
    let token = DeviceToken.generate()
    let device = Device(name: name, tokenHash: DeviceToken.hash(token))
    try await device.create(on: db)
    return (device, token)
  }

  static func list(on db: any Database) async throws -> [Device] {
    try await Device.query(on: db).sort(\.$createdAt).all()
  }

  @discardableResult
  static func revoke(_ id: UUID, on db: any Database) async throws -> Device {
    guard let device = try await Device.find(id, on: db) else { throw Abort(.notFound, reason: "No device \(id).") }
    if device.revokedAt == nil {
      device.revokedAt = Date()
      try await device.save(on: db)
    }
    return device
  }
}
