// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

/// SQLite compile-time options for the vendored amalgamation (Linux only).
///
/// Only preprocessor defines are used; the package declares no `unsafeFlags`.
/// Apple platforms link the system SQLite instead and ignore this target's code.
let amalgamationDefines: [CSetting] = [
    .define("SQLITE_THREADSAFE", to: "1", .when(platforms: [.linux])),
    .define("SQLITE_DQS", to: "0", .when(platforms: [.linux])),
    .define("SQLITE_DEFAULT_MEMSTATUS", to: "0", .when(platforms: [.linux])),
    .define("SQLITE_OMIT_LOAD_EXTENSION", .when(platforms: [.linux])),
    .define("SQLITE_OMIT_DEPRECATED", .when(platforms: [.linux])),
    .define("SQLITE_ENABLE_API_ARMOR", .when(platforms: [.linux])),
    .define("SQLITE_MAX_EXPR_DEPTH", to: "1000", .when(platforms: [.linux])),
    .define("HAVE_USLEEP", to: "1", .when(platforms: [.linux])),
    .define("SQLITE_ENABLE_FTS5", .when(platforms: [.linux])),
    .define("SQLITE_ENABLE_MATH_FUNCTIONS", .when(platforms: [.linux])),
    .define("SQLITE_ENABLE_PERCENTILE", .when(platforms: [.linux])),
    .define("SQLITE_ENABLE_RTREE", .when(platforms: [.linux])),
    .define("_GNU_SOURCE", .when(platforms: [.linux])),
]

/// The same options for the prefixed engine of the `IsolatedEngine` trait, which is
/// compiled on every platform when the trait is enabled.
let isolatedEngineDefines: [CSetting] = [
    .define("SQLITE_THREADSAFE", to: "1"),
    .define("SQLITE_DQS", to: "0"),
    .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
    .define("SQLITE_OMIT_LOAD_EXTENSION"),
    .define("SQLITE_OMIT_DEPRECATED"),
    .define("SQLITE_ENABLE_API_ARMOR"),
    .define("SQLITE_MAX_EXPR_DEPTH", to: "1000"),
    .define("HAVE_USLEEP", to: "1"),
    .define("SQLITE_ENABLE_FTS5"),
    .define("SQLITE_ENABLE_MATH_FUNCTIONS"),
    .define("SQLITE_ENABLE_PERCENTILE"),
    .define("SQLITE_ENABLE_RTREE"),
    // The session extension needs both. Only the SQLiteChangesets trait turns them on.
    .define("SQLITE_ENABLE_SESSION", .when(traits: ["SQLiteChangesets"])),
    .define("SQLITE_ENABLE_PREUPDATE_HOOK", .when(traits: ["SQLiteChangesets"])),
    .define("_GNU_SOURCE", .when(platforms: [.linux])),
]

/// Set on the C targets when the `IsolatedEngine` trait is enabled.
let isolatedEngineFlag: CSetting = .define("SQLITESWIFT_ISOLATED_ENGINE", .when(traits: ["IsolatedEngine"]))

let package = Package(
    name: "Swift-SQLite",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "SQLiteSwift", targets: ["SQLiteSwift"]),
        .library(name: "SQLiteSwiftTesting", targets: ["SQLiteSwiftTesting"]),
        // Opt-in model layer (see Documentation/MODEL-ARCHITECTURE.md).
        .library(name: "SQLiteSwiftModels", targets: ["SQLiteSwiftModels"]),
        .library(name: "SQLiteSwiftModelContext", targets: ["SQLiteSwiftModelContext"]),
        // Bridges to the Swift server ecosystem; each is switched on by a trait.
        .library(name: "SQLiteSwiftServer", targets: ["SQLiteSwiftServer"]),
        // Record codecs for Swift-JSON values; switched on by the SwiftJSON trait.
        .library(name: "SQLiteSwiftJSON", targets: ["SQLiteSwiftJSON"]),
        // Vector search with SQLite-Vector; the engine is compiled in by the SQLiteVector trait.
        .library(name: "SQLiteSwiftVector", targets: ["SQLiteSwiftVector"]),
        // Typo-tolerant search on top of FTS5; no trait and no dependency.
        .library(name: "SQLiteSwiftSearch", targets: ["SQLiteSwiftSearch"]),
        // Logical changesets; SQLite's session extension is compiled in by the SQLiteChangesets trait.
        .library(name: "SQLiteSwiftChangesets", targets: ["SQLiteSwiftChangesets"]),
    ],
    // Every trait is off by default, so a consumer's dependency graph stays empty
    // unless it asks for a bridge.
    traits: [
        .trait(name: "Metrics", description: "SQLiteMetricsObserver for swift-metrics."),
        .trait(name: "Tracing", description: "SQLiteTracingObserver for swift-distributed-tracing."),
        .trait(name: "Logging", description: "SQLiteLoggingObserver for swift-log."),
        .trait(name: "ServiceLifecycle", description: "SQLiteDatabaseService for swift-service-lifecycle."),
        .trait(name: "SwiftJSON", description: "Record codecs for exact Swift-JSON values (SQLiteSwiftJSON)."),
        .trait(
            name: "IsolatedEngine",
            description: "Link the vendored SQLite with sqliteswift_-prefixed symbols on every platform, isolated from any other SQLite in the process."
        ),
        .trait(
            name: "SQLiteVector",
            description: "Compile SQLite-Vector into the prefixed engine and register it on connections that declare vector columns (SQLiteSwiftVector).",
            enabledTraits: ["IsolatedEngine"]
        ),
        .trait(
            name: "SQLiteChangesets",
            description: "Compile SQLite's session extension into the prefixed engine, to capture and apply logical changesets (SQLiteSwiftChangesets).",
            enabledTraits: ["IsolatedEngine"]
        ),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-metrics.git", from: "2.13.0"),
        .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.7.4"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.17.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.13.0"),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", "1.10.0"..<"3.0.0"),
    ],
    targets: [
        // Pinned, unmodified SQLite amalgamation. `shim.c` compiles it on Linux only;
        // see Sources/CSQLiteSwift/PROVENANCE.md and THIRD_PARTY_NOTICES.md.
        .target(
            name: "CSQLiteSwift",
            exclude: ["sqlite3.c", "PROVENANCE.md"],
            sources: ["shim.c", "thread.c"],
            cSettings: amalgamationDefines + [isolatedEngineFlag],
            linkerSettings: [
                .linkedLibrary("pthread", .when(platforms: [.linux])),
                .linkedLibrary("m", .when(platforms: [.linux])),
            ]
        ),
        // Wrappers for SQLite's variadic C functions (sqlite3_db_config); original
        // to this package, built on every platform against the engine in use.
        // The IsolatedEngine trait's engine: the same unmodified amalgamation, compiled
        // with generated symbol prefixes (Scripts/generate-isolated-prefix.sh).
        .target(
            name: "CSQLiteSwiftIsolated",
            exclude: ["isolated_prefix.h", "vendor"],
            sources: ["engine.c"],
            cSettings: isolatedEngineDefines,
            linkerSettings: [
                .linkedLibrary("pthread", .when(platforms: [.linux])),
                .linkedLibrary("m", .when(platforms: [.linux])),
            ]
        ),
        // SQLite-Vector, unmodified (see Sources/CSQLiteSwiftVector/PROVENANCE.md),
        // compiled against the prefixed engine with its own helpers prefixed too
        // (Scripts/generate-vector-prefix.sh). Without the trait only stubs remain.
        .target(
            name: "CSQLiteSwiftVector",
            exclude: ["vendor", "headers", "compat", "vector_prefix.h", "vector_symbols.h", "PROVENANCE.md"],
            cSettings: isolatedEngineDefines + [
                .define("SQLITESWIFT_VECTOR", .when(traits: ["SQLiteVector"])),
                .headerSearchPath("compat"),
                .headerSearchPath("headers"),
                .headerSearchPath("vendor/sqlite-vector"),
            ],
            linkerSettings: [
                .linkedLibrary("m", .when(platforms: [.linux])),
                .linkedLibrary("pthread", .when(platforms: [.linux])),
            ]
        ),
        // SQLite's session extension for Swift; without the trait it is empty.
        .target(
            name: "CSQLiteSwiftChangesets",
            exclude: ["headers"],
            cSettings: isolatedEngineDefines + [
                .define("SQLITESWIFT_CHANGESETS", .when(traits: ["SQLiteChangesets"])),
                .headerSearchPath("headers"),
            ]
        ),
        .target(
            name: "CSQLiteSwiftSupport",
            cSettings: [isolatedEngineFlag],
            linkerSettings: [
                .linkedLibrary("sqlite3", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS]))
            ]
        ),
        .target(
            name: "SQLiteSwift",
            dependencies: [
                .target(name: "CSQLiteSwift", condition: .when(platforms: [.linux])),
                .target(name: "CSQLiteSwiftIsolated", condition: .when(traits: ["IsolatedEngine"])),
                "CSQLiteSwiftSupport",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SQLiteSwiftTesting",
            dependencies: ["SQLiteSwift"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Opt-in model layer: records, conditional writes and the change stream
        // (server-safe), and the main-actor editing context on top of it.
        .target(
            name: "SQLiteSwiftModels",
            dependencies: ["SQLiteSwift"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SQLiteSwiftModelContext",
            dependencies: ["SQLiteSwiftModels", "SQLiteSwift"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SQLiteSwiftServer",
            dependencies: [
                "SQLiteSwift",
                .product(name: "Metrics", package: "swift-metrics", condition: .when(traits: ["Metrics"])),
                .product(name: "Tracing", package: "swift-distributed-tracing", condition: .when(traits: ["Tracing"])),
                .product(name: "Logging", package: "swift-log", condition: .when(traits: ["Logging"])),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle", condition: .when(traits: ["ServiceLifecycle"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SQLiteSwiftJSON",
            dependencies: [
                "SQLiteSwift", "SQLiteSwiftModels",
                .product(name: "JSON", package: "swift-json", condition: .when(traits: ["SwiftJSON"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SQLiteSwiftVector",
            dependencies: [
                "SQLiteSwift",
                .target(name: "CSQLiteSwiftVector", condition: .when(traits: ["SQLiteVector"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SQLiteSwiftSearch",
            dependencies: ["SQLiteSwift", "SQLiteSwiftModels", "SQLiteSwiftVector"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftSearchTests",
            dependencies: ["SQLiteSwiftSearch", "SQLiteSwiftModels", "SQLiteSwiftVector", "SQLiteSwift", "SQLiteSwiftTesting"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SQLiteSwiftChangesets",
            dependencies: [
                "SQLiteSwift",
                .target(name: "CSQLiteSwiftIsolated", condition: .when(traits: ["SQLiteChangesets"])),
                .target(name: "CSQLiteSwiftChangesets", condition: .when(traits: ["SQLiteChangesets"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftChangesetsTests",
            dependencies: ["SQLiteSwiftChangesets", "SQLiteSwift", "SQLiteSwiftTesting"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftVectorTests",
            dependencies: ["SQLiteSwiftVector", "SQLiteSwift", "SQLiteSwiftTesting"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftJSONTests",
            dependencies: [
                "SQLiteSwiftJSON", "SQLiteSwiftModels", "SQLiteSwift", "SQLiteSwiftTesting",
                .product(name: "JSON", package: "swift-json", condition: .when(traits: ["SwiftJSON"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftServerTests",
            dependencies: [
                "SQLiteSwiftServer", "SQLiteSwift", "SQLiteSwiftTesting",
                .product(name: "MetricsTestKit", package: "swift-metrics", condition: .when(traits: ["Metrics"])),
                .product(name: "InMemoryTracing", package: "swift-distributed-tracing", condition: .when(traits: ["Tracing"])),
                .product(name: "Logging", package: "swift-log", condition: .when(traits: ["Logging"])),
                .product(name: "ServiceLifecycleTestKit", package: "swift-service-lifecycle", condition: .when(traits: ["ServiceLifecycle"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftModelContextTests",
            dependencies: ["SQLiteSwiftModelContext", "SQLiteSwiftModels", "SQLiteSwift", "SQLiteSwiftTesting"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftModelsTests",
            dependencies: ["SQLiteSwiftModels", "SQLiteSwift", "SQLiteSwiftTesting"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SQLiteSwiftTests",
            dependencies: ["SQLiteSwift", "SQLiteSwiftTesting"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
