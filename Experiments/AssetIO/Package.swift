// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// Measures incremental BLOB and chunked asset I/O (issue #70). A separate package, so
// the library's dependency graph stays empty. Run in release mode; see README.md.
let package = Package(
    name: "AssetIO",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [.package(name: "Swift-SQLite", path: "../..")],
    targets: [.executableTarget(name: "AssetIO", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
    ])],
    swiftLanguageModes: [.v6]
)
