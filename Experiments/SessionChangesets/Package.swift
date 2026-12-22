// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// S1 (#71): qualifies the SQLite Session Extension in an isolated candidate build.
// The C target compiles the repository's pinned, unmodified amalgamation with the two
// flags the extension needs. Nothing here is linked into SQLiteSwift.
let package = Package(
    name: "SessionChangesets",
    targets: [
        .target(
            name: "CSQLiteSession",
            cSettings: [
                .define("SQLITE_ENABLE_SESSION"),
                .define("SQLITE_ENABLE_PREUPDATE_HOOK"),
                .define("SQLITE_THREADSAFE", to: "1"),
                .define("SQLITE_DQS", to: "0"),
                .define("SQLITE_OMIT_LOAD_EXTENSION"),
                .define("SQLITE_OMIT_DEPRECATED"),
                .define("SQLITE_ENABLE_API_ARMOR"),
                .define("SQLITE_ENABLE_FTS5"),
                .define("HAVE_USLEEP", to: "1"),
                .define("_GNU_SOURCE", .when(platforms: [.linux])),
            ],
            linkerSettings: [.linkedLibrary("pthread", .when(platforms: [.linux])),
                             .linkedLibrary("m", .when(platforms: [.linux]))]
        ),
        .testTarget(name: "SessionChangesetsTests", dependencies: ["CSQLiteSession"]),
        .executableTarget(name: "ChangesetMemory", dependencies: ["CSQLiteSession"]),
    ],
    swiftLanguageModes: [.v6]
)
