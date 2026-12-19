// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
//
// Architecture spike, not part of the library: the repository's pinned SQLite
// amalgamation with sqliteai/fractional-indexing compiled in and exposed as SQL
// functions (order_key_between, order_keys_between, order_key_valid).
// Uses unsafeFlags (include paths), which the root package never does.
import PackageDescription

let root = Context.packageDirectory
let repository = root + "/../.."

let package = Package(
    name: "OrderKeySpike",
    platforms: [.macOS(.v15)],
    targets: [
        .target(
            name: "CSpikeEngine",
            cSettings: [
                .define("SQLITE_CORE"),
                .define("SQLITE_THREADSAFE", to: "1"),
                .define("SQLITE_DQS", to: "0"),
                .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
                .define("SQLITE_OMIT_LOAD_EXTENSION"),
                .define("SQLITE_OMIT_DEPRECATED"),
                .define("SQLITE_ENABLE_API_ARMOR"),
                .define("HAVE_USLEEP", to: "1"),
                .define("_GNU_SOURCE"),
                .unsafeFlags(["-O2", "-I", repository + "/Sources/CSQLiteSwift"]),
            ],
            linkerSettings: [.linkedLibrary("m"), .linkedLibrary("pthread", .when(platforms: [.linux]))]),
        .executableTarget(
            name: "OrderKeySpike",
            dependencies: ["CSpikeEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
