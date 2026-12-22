// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// S1 (#71): a single SQLiteSwift writer for evaluating page/WAL replication with a
// disposable local destination (run.sh). Not part of the shipping graph.
let package = Package(
    name: "Replication",
    platforms: [.macOS(.v15)],
    dependencies: [.package(name: "Swift-SQLite", path: "../..")],
    targets: [.executableTarget(name: "ReplicationProbe", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
    ])],
    swiftLanguageModes: [.v6]
)
