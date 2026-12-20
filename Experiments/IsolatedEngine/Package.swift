// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
//
// P1 (#64) experiment, outside the shipping graph: SQLiteSwift's unchanged sources
// built against the repository's vendored amalgamation with every external C symbol
// prefixed, next to the platform's own libsqlite3 in one process. Linux only for now:
// on Apple platforms SQLiteSwift imports the system SQLite3 module directly.
import PackageDescription

let amalgamationDefines: [CSetting] = [
    .define("SQLITE_THREADSAFE", to: "1"),
    .define("SQLITE_DQS", to: "0"),
    .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
    .define("SQLITE_OMIT_LOAD_EXTENSION"),
    .define("SQLITE_OMIT_DEPRECATED"),
    .define("SQLITE_ENABLE_API_ARMOR"),
    .define("SQLITE_MAX_EXPR_DEPTH", to: "1000"),
    .define("HAVE_USLEEP", to: "1"),
    .define("SQLITE_ENABLE_FTS5"),
    .define("_GNU_SOURCE"),
]

let package = Package(
    name: "IsolatedEngine",
    platforms: [.macOS(.v15), .iOS(.v18)],
    targets: [
        // The vendored engine, prefixed. Same module name as the repository's target, so
        // SQLiteSwift's `internal import CSQLiteSwift` compiles unchanged.
        .target(
            name: "CSQLiteSwift",
            exclude: ["private"],
            sources: ["shim.c", "thread_shim.c"],
            cSettings: amalgamationDefines,
            linkerSettings: [.linkedLibrary("pthread", .when(platforms: [.linux])), .linkedLibrary("m", .when(platforms: [.linux]))]
        ),
        .target(name: "CSQLiteSwiftSupport", sources: ["support_shim.c"]),
        // Symlinks to the repository's unchanged sources.
        .target(name: "SQLiteSwift", dependencies: ["CSQLiteSwift", "CSQLiteSwiftSupport"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "SQLiteSwiftTesting", dependencies: ["SQLiteSwift"], swiftSettings: [.swiftLanguageMode(.v6)]),
        // The platform's libsqlite3, for coexistence.
        .systemLibrary(name: "CSystemSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "SystemEngine", dependencies: ["CSystemSQLite"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "Coexistence", dependencies: ["SQLiteSwift", "SQLiteSwiftTesting", "SystemEngine"],
                          swiftSettings: [.swiftLanguageMode(.v6)]),
        // The repository's full SQLiteSwift suite, unchanged, against the prefixed engine.
        .testTarget(name: "SQLiteSwiftTests", dependencies: ["SQLiteSwift", "SQLiteSwiftTesting"],
                    swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
