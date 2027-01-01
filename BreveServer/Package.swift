// swift-tools-version: 6.2

import PackageDescription

// The Breve sync server (see SYNC-API.md): Vapor 4, Fluent and PostgreSQL. Builds on macOS for
// development and on Ubuntu 26.04 for deployment. Shares its wire types with the app through
// BreveSyncAPI.
let package = Package(
  name: "BreveServer",
  platforms: [
    .macOS(.v26)
  ],
  products: [
    .executable(name: "breve-server", targets: ["breve-server"]),
    // For SyncIntegration's end-to-end tests, which run the server in-process.
    .library(name: "App", targets: ["App"]),
  ],
  dependencies: [
    .package(path: "../BreveSyncAPI"),
    .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
    .package(url: "https://github.com/vapor/fluent.git", from: "4.13.0"),
    .package(url: "https://github.com/vapor/fluent-postgres-driver.git", from: "2.14.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"6.0.0"),
  ],
  targets: [
    // All the server's logic, as a library so the tests can use it.
    .target(
      name: "App",
      dependencies: [
        .product(name: "BreveSyncAPI", package: "BreveSyncAPI"),
        .product(name: "Vapor", package: "vapor"),
        .product(name: "Fluent", package: "fluent"),
        .product(name: "FluentPostgresDriver", package: "fluent-postgres-driver"),
        .product(name: "Crypto", package: "swift-crypto"),
      ]
    ),
    // The `breve-server` command: `serve`, `migrate`, `devices …`, `purge-tombstones`.
    .executableTarget(
      name: "breve-server",
      dependencies: [
        .target(name: "App"),
        .product(name: "Vapor", package: "vapor"),
      ]
    ),
    .testTarget(
      name: "AppTests",
      dependencies: [
        .target(name: "App"),
        .product(name: "VaporTesting", package: "vapor"),
      ]
    ),
  ]
)
