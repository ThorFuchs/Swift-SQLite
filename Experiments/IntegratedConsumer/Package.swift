// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// I1 (#72): an independent SwiftPM consumer of Swift-SQLite. It depends on the
// published repository at a fixed revision, like any outside package would, and owns
// its schema, fixtures and policies. run.sh can point it at a local checkout instead.
//
// The consumer's own `Vector` trait turns on Swift-SQLite's `SQLiteVector` trait.
// Without it (the default), the same code runs as the negative consumer: vector
// search is unavailable and must fail explicitly. `Changesets` does the same for
// `SQLiteChangesets`.
let package = Package(
    name: "IntegratedConsumer",
    platforms: [.macOS(.v15), .iOS(.v18)],
    traits: [
        .trait(name: "Vector", description: "Build Swift-SQLite with its SQLiteVector trait."),
        .trait(name: "Changesets", description: "Build Swift-SQLite with its SQLiteChangesets trait."),
    ],
    dependencies: [
        .package(
            url: "https://github.com/ThorFuchs/Swift-SQLite.git",
            revision: "dc8c57425c9bffebabfcef5b359f1783085380a6",
            traits: [
                .trait(name: "SQLiteVector", condition: .when(traits: ["Vector"])),
                .trait(name: "SQLiteChangesets", condition: .when(traits: ["Changesets"])),
            ]
        ),
    ],
    targets: [
        .executableTarget(name: "IntegratedConsumer", dependencies: [
            .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftModels", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftVector", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftChangesets", package: "Swift-SQLite"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
