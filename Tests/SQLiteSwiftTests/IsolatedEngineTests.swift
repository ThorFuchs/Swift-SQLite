// SPDX-License-Identifier: Apache-2.0

#if IsolatedEngine
import Foundation
import SQLiteSwift
import SQLiteSwiftTesting
import Testing

#if canImport(Darwin)
import Darwin
private var everywhere: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: -2) }  // RTLD_DEFAULT
private let systemLibrary = "/usr/lib/libsqlite3.dylib"
#elseif canImport(Glibc)
import Glibc
private var everywhere: UnsafeMutableRawPointer? { nil }  // RTLD_DEFAULT
private let systemLibrary = "libsqlite3.so.0"
#endif

private typealias LibVersion = @convention(c) () -> UnsafePointer<CChar>?

/// `SQLITE_VERSION` of the vendored amalgamation, read from its header.
private func vendoredVersion() throws -> String {
    let header = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/CSQLiteSwift/include/sqlite3.h")
    let text = try String(contentsOf: header, encoding: .utf8)
    let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("#define SQLITE_VERSION ") })
    return try #require(line.split(separator: "\"").dropFirst().first.map(String.init))
}

private func libVersion(_ handle: UnsafeMutableRawPointer?, _ symbol: String) -> String? {
    guard let address = dlsym(handle, symbol) else { return nil }
    return unsafeBitCast(address, to: LibVersion.self)().map { String(cString: $0) }
}

/// The IsolatedEngine trait: the vendored engine, linked with prefixed symbols on
/// every platform, next to whatever other SQLite the process loads.
@Suite("Isolated engine")
struct IsolatedEngineTests {
    @Test("SQLiteSwift runs the vendored engine through prefixed symbols")
    func prefixedEngine() async throws {
        let expected = try vendoredVersion()
        #expect(libVersion(everywhere, "sqliteswift_sqlite3_libversion") == expected)

        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(.rollbackStore(path: directory.file("isolated.sqlite")), migrations: [])
        let settings = try await database.effectiveSettings()
        await database.close()
        #expect(settings.sqliteVersion == expected)
        #expect(settings.compileOptions.contains("OMIT_LOAD_EXTENSION"))
        for option in ["ENABLE_FTS5", "ENABLE_MATH_FUNCTIONS", "ENABLE_PERCENTILE", "ENABLE_RTREE"] {
            #expect(settings.compileOptions.contains(option), "compile option \(option) missing")
        }
    }

    @Test("A second SQLite in the process keeps its own symbols")
    func coexistsWithSystemSQLite() async throws {
        #if os(Linux)
        // Nothing in this process defines SQLite's own names until a library does.
        #expect(dlsym(everywhere, "sqlite3_open_v2") == nil)
        #endif
        guard let system = dlopen(systemLibrary, RTLD_NOW | RTLD_LOCAL) else {
            // Some minimal images ship no system SQLite; nothing can clash there.
            print("isolated engine: no \(systemLibrary) to load next to the vendored engine")
            return
        }
        defer { dlclose(system) }
        let systemVersion = try #require(libVersion(system, "sqlite3_libversion"))
        let own = try #require(dlsym(everywhere, "sqliteswift_sqlite3_open_v2"))
        #expect(dlsym(system, "sqlite3_open_v2") != own)
        print("isolated engine: system SQLite \(systemVersion) loaded next to vendored \(try vendoredVersion())")

        // Both engines serve their own connections in the same process.
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(.rollbackStore(path: directory.file("both.sqlite")), migrations: [])
        let settings = try await database.effectiveSettings()
        await database.close()
        #expect(settings.sqliteVersion == (try vendoredVersion()))
        #expect(libVersion(system, "sqlite3_libversion") == systemVersion)
    }
}
#endif
