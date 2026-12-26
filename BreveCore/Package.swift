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
  ],
  targets: [
    .target(
      name: "BreveCore",
      dependencies: [
        .product(name: "SQLiteData", package: "sqlite-data"),
        .product(name: "GRDB", package: "GRDB.swift"),
      ]
    ),
    .testTarget(
      name: "BreveCoreTests",
      dependencies: [
        "BreveCore"
      ]
    ),
  ]
)
