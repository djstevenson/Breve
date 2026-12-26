// swift-tools-version: 6.2

import PackageDescription

// End-to-end tests of sync: the real BreveServer, in-process, with BreveCore's sync engine on
// two in-memory "Macs" talking to it over HTTP. Test-only, macOS-only (BreveCore needs
// CloudKit), and kept apart so BreveServer still builds on Linux.
//
// Needs the test database: `docker compose up -d db` in BreveServer/.
let package = Package(
  name: "SyncIntegration",
  platforms: [
    .macOS(.v26)
  ],
  dependencies: [
    .package(path: "../BreveCore"),
    .package(path: "../BreveServer"),
    .package(path: "../BreveSyncAPI"),
    // Already used by BreveServer; listed for VaporTesting.
    .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
  ],
  targets: [
    .testTarget(
      name: "SyncIntegrationTests",
      dependencies: [
        .product(name: "BreveCore", package: "BreveCore"),
        .product(name: "App", package: "BreveServer"),
        .product(name: "BreveSyncAPI", package: "BreveSyncAPI"),
        .product(name: "VaporTesting", package: "vapor"),
      ]
    )
  ]
)
