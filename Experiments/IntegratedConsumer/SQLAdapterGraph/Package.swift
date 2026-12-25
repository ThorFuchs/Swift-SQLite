// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// I1 (#72): the Swift-SQL adapter in its own consumer graph, separate from the
// integrated consumer one directory up. Swift-SQL builds the queries; its
// SQLSQLiteAdapter (trait SQLiteAdapter) hands them to a SQLiteSwift transaction.
// Both packages are pinned to revisions; the Swift-SQLite pin is the same as the
// integrated consumer's and satisfies Swift-SQL's `from: "1.7.0"`.
let package = Package(
    name: "SQLAdapterGraph",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git",
                 revision: "dc8c57425c9bffebabfcef5b359f1783085380a6"),
        .package(url: "https://github.com/ThorFuchs/Swift-SQL.git",
                 revision: "d09b2e072ed847e30fa23afa13f1a18ad591d1f3", traits: ["SQLiteAdapter"]),
    ],
    targets: [
        .executableTarget(name: "SQLAdapterConsumer", dependencies: [
            .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftModels", package: "Swift-SQLite"),
            .product(name: "SQL", package: "Swift-SQL"),
            .product(name: "SQLSQLiteAdapter", package: "Swift-SQL"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
