// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
//
// V1 (#66) step 1, an experiment and not part of the library: SQLite-Vector 1.2.0
// compiled statically into the repository's pinned engine with the IsolatedEngine
// prefix map, and registered explicitly on chosen connections. No unsafeFlags, so
// it builds the way the root package would have to: AVX2 and AVX-512 kernels are
// compiled empty and the extension falls back to SSE2 (x86_64) or NEON (arm64).
import PackageDescription

let engineDefines: [CSetting] = [
    .define("SQLITE_THREADSAFE", to: "1"),
    .define("SQLITE_DQS", to: "0"),
    .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
    .define("SQLITE_OMIT_LOAD_EXTENSION"),
    .define("SQLITE_OMIT_DEPRECATED"),
    .define("SQLITE_ENABLE_API_ARMOR"),
    .define("SQLITE_MAX_EXPR_DEPTH", to: "1000"),
    .define("HAVE_USLEEP", to: "1"),
    .define("SQLITE_ENABLE_FTS5"),
    .define("_GNU_SOURCE", .when(platforms: [.linux])),
]

let package = Package(
    name: "VectorProfile",
    platforms: [.macOS(.v15)],
    targets: [
        .target(
            name: "CVectorEngine",
            exclude: ["vendor", "headers", "compat", "vector_prefix.h"],
            cSettings: engineDefines + [.headerSearchPath("compat"), .headerSearchPath("headers"), .headerSearchPath("vendor/sqlite-vector")],
            linkerSettings: [.linkedLibrary("m"), .linkedLibrary("pthread", .when(platforms: [.linux]))]
        ),
        .executableTarget(
            name: "VectorProbe",
            dependencies: ["CVectorEngine"],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(MainActor.self)]
        ),
    ]
)
