// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "BreveCore",
  platforms: [
    .iOS(.v26),
    .macOS(.v26),
  ],
  products: [
    .library(name: "BreveCore", targets: ["BreveCore"])
  ],
  dependencies: [
    .package(url: "https://github.com/pointfreeco/sqlite-data", from: "1.13.0"),
    // Already used by SQLiteData; listed for DatabaseRegionObservation (see BreveSync).
    .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
    // Our own wire types for the Breve sync server (see SYNC-API.md).
    .package(path: "../BreveSyncAPI"),
  ],
  targets: [
    .target(
      name: "BreveCore",
      dependencies: [
        .product(name: "SQLiteData", package: "sqlite-data"),
        .product(name: "GRDB", package: "GRDB.swift"),
        .product(name: "BreveSyncAPI", package: "BreveSyncAPI"),
      ]
    ),
    .testTarget(
      name: "BreveCoreTests",
      dependencies: [
        "BreveCore",
        .product(name: "BreveSyncAPI", package: "BreveSyncAPI"),
      ]
    ),
  ]
)
