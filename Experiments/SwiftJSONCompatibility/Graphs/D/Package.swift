// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// An existing application that stays on Swift-JSON 1.x with the codecs.
let package = Package(
    name: "GraphD",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", revision: "5a8a35ad619ef7cd1e741f99d91e075bd979a0ea", traits: ["SwiftJSON"]),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", exact: "1.14.1"),
    ],
    targets: [.testTarget(name: "CodecTests", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
        .product(name: "SQLiteSwiftJSON", package: "Swift-SQLite"),
        .product(name: "SQLiteSwiftModels", package: "Swift-SQLite"),
        .product(name: "JSON", package: "Swift-JSON"),
    ])],
    swiftLanguageModes: [.v6]
)
