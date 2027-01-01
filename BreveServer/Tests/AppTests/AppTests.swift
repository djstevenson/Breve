@testable import App
import BreveSyncAPI
import Fluent
import Testing
import VaporTesting

// Every test shares the `breve_test` database (start it with `docker compose up -d db`), so
// they all live inside one serialized suite; nested suites inherit `.serialized`.
@Suite(.serialized) struct ServerTests {}

/// Runs `test` against a freshly migrated, empty test database.
func withTestApp(_ test: (Application) async throws -> Void) async throws {
  try await withApp(configure: { app in
    try await configure(app)
    try await app.autoRevert()
    try await app.autoMigrate()
  }) { app in
    try await test(app)
  }
}

/// `Authorization: Bearer <token>`.
func bearer(_ token: String) -> HTTPHeaders {
  var headers = HTTPHeaders()
  headers.bearerAuthorization = BearerAuthorization(token: token)
  return headers
}

extension ServerTests {
  @Suite struct AuthTests {
    @Test func infoNeedsAValidToken() async throws {
      try await withTestApp { app in
        let (device, token) = try await DeviceAdmin.add(named: "Work Mac", on: app.db)

        try await app.testing().test(.GET, "/v1/info", headers: bearer(token)) { response in
          #expect(response.status == .ok)
          let info = try response.content.decode(InfoResponse.self)
          #expect(info.apiVersion == SyncAPI.version)
          #expect(info.deviceID == device.id)
          #expect(info.deviceName == "Work Mac")
          #expect(info.latestSeq == 0)
        }

        for headers in [HTTPHeaders(), bearer("not-a-token")] {
          try await app.testing().test(.GET, "/v1/info", headers: headers) { response in
            #expect(response.status == .unauthorized)
            let error = try response.content.decode(ErrorResponse.self)
            #expect(error.reason == "Unknown or revoked device token.")
          }
        }
      }
    }

    @Test func serverIDIsStableUntilTheDatabaseIsMadeAfresh() async throws {
      try await withTestApp { app in
        func serverID() async throws -> UUID {
          let (_, token) = try await DeviceAdmin.add(named: "Work Mac", on: app.db)
          var id: UUID?
          try await app.testing().test(.GET, "/v1/info", headers: bearer(token)) { response in
            id = try response.content.decode(InfoResponse.self).serverID
          }
          return try #require(id)
        }
        let first = try await serverID()
        #expect(try await serverID() == first)

        try await app.autoRevert()
        try await app.autoMigrate()
        #expect(try await serverID() != first)
      }
    }

    @Test func revokedDevicesAreRefused() async throws {
      try await withTestApp { app in
        let (device, token) = try await DeviceAdmin.add(named: "Old Mac", on: app.db)
        try await DeviceAdmin.revoke(device.requireID(), on: app.db)
        try await app.testing().test(.GET, "/v1/info", headers: bearer(token)) { response in
          #expect(response.status == .unauthorized)
        }
      }
    }

    @Test func tokensAreHashedAndLastSeenIsRecorded() async throws {
      try await withTestApp { app in
        let (device, token) = try await DeviceAdmin.add(named: "Work Mac", on: app.db)
        #expect(device.tokenHash == DeviceToken.hash(token))
        #expect(device.tokenHash != token)
        #expect(token.count == 43)  // 32 bytes, base64url without padding
        #expect(DeviceToken.generate() != DeviceToken.generate())

        try await app.testing().test(.GET, "/v1/info", headers: bearer(token))
        let seen = try #require(try await Device.find(device.id, on: app.db))
        #expect(seen.lastSeenAt != nil)
      }
    }

    @Test func deviceAdmin() async throws {
      try await withTestApp { app in
        await #expect(throws: (any Error).self) { try await DeviceAdmin.add(named: "  ", on: app.db) }
        _ = try await DeviceAdmin.add(named: "Work Mac", on: app.db)
        let (home, _) = try await DeviceAdmin.add(named: "Home Mac", on: app.db)
        try await DeviceAdmin.revoke(home.requireID(), on: app.db)
        let devices = try await DeviceAdmin.list(on: app.db)
        #expect(devices.map(\.name) == ["Work Mac", "Home Mac"])
        #expect(devices.map { $0.revokedAt != nil } == [false, true])
        await #expect(throws: (any Error).self) { try await DeviceAdmin.revoke(UUID(), on: app.db) }
      }
    }

    @Test func unknownRoutesAnswerWithTheErrorShape() async throws {
      try await withTestApp { app in
        let (_, token) = try await DeviceAdmin.add(named: "Work Mac", on: app.db)
        try await app.testing().test(.GET, "/v1/nothing", headers: bearer(token)) { response in
          #expect(response.status == .notFound)
          let error = try response.content.decode(ErrorResponse.self)
          #expect(error.reason == "Not Found")
        }
      }
    }
  }
}
