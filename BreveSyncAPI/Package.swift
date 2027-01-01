// swift-tools-version: 6.2

import PackageDescription

// The wire format shared by the Breve app and BreveServer: Foundation only, so it builds on
// macOS and Linux. It must never depend on BreveCore, SQLiteData, GRDB, CloudKit or Vapor.
let package = Package(
  name: "BreveSyncAPI",
  platforms: [
    .iOS(.v26),
    .macOS(.v26),
  ],
  products: [
    .library(name: "BreveSyncAPI", targets: ["BreveSyncAPI"])
  ],
  targets: [
    .target(name: "BreveSyncAPI"),
    .testTarget(name: "BreveSyncAPITests", dependencies: ["BreveSyncAPI"]),
  ]
)
