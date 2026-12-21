// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// The core next to the application's own Swift-JSON 2.0.0, trait off.
let package = Package(
    name: "GraphB",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", revision: "5a8a35ad619ef7cd1e741f99d91e075bd979a0ea"),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", exact: "2.0.0"),
    ],
    targets: [.testTarget(name: "CoreTests", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
        .product(name: "JSON", package: "Swift-JSON"),
    ])],
    swiftLanguageModes: [.v6]
)
