// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// The codecs (trait SwiftJSON) with the application's exact Swift-JSON 2.0.0.
let package = Package(
    name: "GraphC",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", revision: "5a8a35ad619ef7cd1e741f99d91e075bd979a0ea", traits: ["SwiftJSON"]),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", exact: "2.0.0"),
    ],
    targets: [.testTarget(name: "CodecTests", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
        .product(name: "SQLiteSwiftJSON", package: "Swift-SQLite"),
        .product(name: "SQLiteSwiftModels", package: "Swift-SQLite"),
        .product(name: "JSON", package: "Swift-JSON"),
    ])],
    swiftLanguageModes: [.v6]
)
