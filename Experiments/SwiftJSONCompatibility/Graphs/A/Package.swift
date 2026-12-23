// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// The core alone: no trait, no Swift-JSON. The graph must hold Swift-SQLite only.
let package = Package(
    name: "GraphA",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", revision: "5a8a35ad619ef7cd1e741f99d91e075bd979a0ea"),
    ],
    targets: [.testTarget(name: "CoreTests", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
    ])],
    swiftLanguageModes: [.v6]
)
