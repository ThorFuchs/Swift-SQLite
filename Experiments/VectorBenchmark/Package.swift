// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// Measures vector search through the SQLiteSwiftVector product (issue #66). A separate
// package, so the library's dependency graph stays empty. Run in release mode; see README.md.
let package = Package(
    name: "VectorBenchmark",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [.package(name: "Swift-SQLite", path: "../..", traits: ["SQLiteVector"])],
    targets: [.executableTarget(name: "VectorBenchmark", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
        .product(name: "SQLiteSwiftVector", package: "Swift-SQLite"),
    ])],
    swiftLanguageModes: [.v6]
)
