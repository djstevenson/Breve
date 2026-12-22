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
  ],
  targets: [
    .target(
      name: "BreveCore",
      dependencies: [
        .product(name: "SQLiteData", package: "sqlite-data")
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
