// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// D1 (#65): an outside consumer that owns its document schema, validation and patch
// policy. Swift-SQLite stores the documents; Swift-JSON's optional products validate,
// address and patch them. Neither library knows about the other's policy.
let package = Package(
    name: "DocumentConsumer",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git",
                 revision: "fcb263bffd00ef3a9f736ad72ea6a7f7af47d332", traits: ["SwiftJSON"]),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", exact: "2.0.2"),
    ],
    targets: [
        .target(name: "DocumentStore", dependencies: [
            .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftModels", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftJSON", package: "Swift-SQLite"),
            .product(name: "JSON", package: "Swift-JSON"),
            .product(name: "JSONSchema", package: "Swift-JSON"),
            .product(name: "JSONPatch", package: "Swift-JSON"),
        ]),
        .executableTarget(name: "DocumentExample", dependencies: ["DocumentStore"]),
        .testTarget(name: "DocumentStoreTests", dependencies: [
            "DocumentStore",
            .product(name: "SQLiteSwiftTesting", package: "Swift-SQLite"),
            .product(name: "JSONPath", package: "Swift-JSON"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
