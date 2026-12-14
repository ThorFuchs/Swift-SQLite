// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
//
// Architecture spike, not part of the library: the repository's pinned SQLite
// amalgamation compiled on every platform (also Apple), with sqlite-vec and
// SQLite-Vector registered statically. Benchmarks both against an exact scan.
// Uses unsafeFlags (SIMD flags, include paths), which the root package never does.
import PackageDescription

let root = Context.packageDirectory
let repository = root + "/../.."
let engineDefines: [CSetting] = [
    .define("SQLITE_CORE"),
    .define("SQLITE_THREADSAFE", to: "1"),
    .define("SQLITE_DQS", to: "0"),
    .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
    .define("SQLITE_OMIT_LOAD_EXTENSION"),
    .define("SQLITE_OMIT_DEPRECATED"),
    .define("SQLITE_ENABLE_API_ARMOR"),
    .define("SQLITE_ENABLE_FTS5"),
    .define("HAVE_USLEEP", to: "1"),
    .define("_GNU_SOURCE"),
]

#if arch(x86_64)
let vecSIMD: [CSetting] = [.define("SQLITE_VEC_ENABLE_AVX"), .unsafeFlags(["-mavx"])]
let isaTargets: [Target] = [
    .target(name: "CSpikeAVX2", path: "Sources/CSpikeAVX2",
            cSettings: [.unsafeFlags(["-O3", "-mavx2", "-mfma", "-I", root + "/Sources/CSpikeEngine/vendor/sqlite-vector"])]),
    .target(name: "CSpikeAVX512", path: "Sources/CSpikeAVX512",
            cSettings: [.unsafeFlags(["-O3", "-mavx512f", "-mavx512bw", "-mavx512vl", "-mavx512dq",
                                      "-I", root + "/Sources/CSpikeEngine/vendor/sqlite-vector"])]),
]
let isaDependencies: [Target.Dependency] = ["CSpikeAVX2", "CSpikeAVX512"]
#else
let vecSIMD: [CSetting] = [.define("SQLITE_VEC_ENABLE_NEON")]
let isaTargets: [Target] = []
let isaDependencies: [Target.Dependency] = []
#endif

let package = Package(
    name: "VectorSpike",
    platforms: [.macOS(.v15)],
    targets: isaTargets + [
        .target(
            name: "CSpikeVec",
            cSettings: engineDefines + vecSIMD + [
                .define("SQLITE_VEC_STATIC"),
                .unsafeFlags(["-O3", "-I", root + "/Sources/CSpikeEngine/include"]),
            ]),
        .target(
            name: "CSpikeEngine",
            dependencies: ["CSpikeVec"] + isaDependencies,
            cSettings: engineDefines + [
                .unsafeFlags(["-O3", "-I", repository + "/Sources/CSQLiteSwift",
                              "-I", root + "/Sources/CSpikeEngine/vendor/sqlite-vector"]),
            ],
            linkerSettings: [.linkedLibrary("m"), .linkedLibrary("pthread", .when(platforms: [.linux]))]),
        .executableTarget(
            name: "VectorSpike",
            dependencies: ["CSpikeEngine"],
            swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Ounchecked"])]),
    ]
)
