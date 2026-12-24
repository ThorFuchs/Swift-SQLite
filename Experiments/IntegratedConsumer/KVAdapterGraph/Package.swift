// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// I1 (#72): Swift-KV's SQLite adapter in its own consumer graph, separate from the
// integrated consumer one directory up. All packages are pinned. The Swift-SQLite pin
// is the same as the integrated consumer's and replaces the adapter's exact 1.7.0.
let package = Package(
    name: "KVAdapterGraph",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git",
                 revision: "80110a71d960bb355696db3f25d4e93bc9e56fbd"),
        .package(url: "https://github.com/ThorFuchs/Swift-KV-SQLite.git",
                 revision: "707e7a71ce6f50030498891f03fbe2a07cc070e8"),
        .package(url: "https://github.com/ThorFuchs/Swift-KV.git",
                 revision: "468458449d6f92bfd7fec24d10967b7883878571"),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", exact: "1.13.0"),
    ],
    targets: [
        .executableTarget(name: "KVAdapterConsumer", dependencies: [
            .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftModels", package: "Swift-SQLite"),
            .product(name: "KVSQLite", package: "Swift-KV-SQLite"),
            .product(name: "KV", package: "Swift-KV"),
            .product(name: "JSON", package: "Swift-JSON"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
