// swift-tools-version: 6.2
// The programs on the website. The site build runs them against the documented release.
import PackageDescription

let package = Package(
    name: "Example",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "Swift-SQLite", path: "../../..")],
    targets: [
        .executableTarget(name: "Store", dependencies: [.product(name: "SQLiteSwift", package: "Swift-SQLite")]),
        .executableTarget(name: "Search", dependencies: [
            .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftSearch", package: "Swift-SQLite"),
        ]),
        .executableTarget(name: "Conformance", dependencies: [
            .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            .product(name: "SQLiteSwiftTesting", package: "Swift-SQLite"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
