// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
//
// Q1 (#67), an experiment and not part of the library: read-only projections
// emitted by Swift-SQL and executed through SQLiteSwift's raw query API, compared
// with hand-written SQL on the same data. Swift-SQL is pinned to the reviewed
// revision; SQLiteSwift is this checkout. The root package gains no dependency.
import PackageDescription

let package = Package(
    name: "SQLProjections",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQL.git", revision: "25233f0b7a1cafcd603e906b2835447f00d25608"),
        .package(name: "Swift-SQLite", path: "../.."),
    ],
    targets: [
        .testTarget(
            name: "SQLProjectionsTests",
            dependencies: [
                .product(name: "SQL", package: "Swift-SQL"),
                .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
