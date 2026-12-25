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
private typealias OpenDatabase = @convention(c) (
    UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>?, Int32, UnsafePointer<CChar>?
) -> Int32
private typealias RowCallback = @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
    UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
) -> Int32
private typealias Execute = @convention(c) (
    OpaquePointer?, UnsafePointer<CChar>?, RowCallback?, UnsafeMutableRawPointer?,
    UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
) -> Int32
private typealias CloseDatabase = @convention(c) (OpaquePointer?) -> Int32
private typealias HeapLimit = @convention(c) (Int64) -> Int64

/// A connection of the system SQLite, reached only through `dlsym`.
private final class SystemConnection {
    private let handle: OpaquePointer
    private let execute: Execute
    private let closeDatabase: CloseDatabase

    init(library: UnsafeMutableRawPointer, path: String) throws {
        let open = unsafeBitCast(try #require(dlsym(library, "sqlite3_open_v2")), to: OpenDatabase.self)
        execute = unsafeBitCast(try #require(dlsym(library, "sqlite3_exec")), to: Execute.self)
        closeDatabase = unsafeBitCast(try #require(dlsym(library, "sqlite3_close")), to: CloseDatabase.self)
        var opened: OpaquePointer?
        // SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let code = open(path, &opened, 0x2 | 0x4, nil)
        if code != 0 { _ = closeDatabase(opened) }
        try #require(code == 0)
        handle = try #require(opened)
    }

    /// Runs `sql` and returns the first column of the last row, if there is one.
    @discardableResult
    func run(_ sql: String) throws -> String? {
        var value: String?
        let code = withUnsafeMutablePointer(to: &value) { result in
            execute(handle, sql, { context, _, columns, _ in
                context?.assumingMemoryBound(to: String?.self).pointee =
                    columns?.pointee.map { String(cString: $0) }
                return 0
            }, result, nil)
        }
        try #require(code == 0, "system SQLite returned \(code) for \(sql)")
        return value
    }

    func close() { #expect(closeDatabase(handle) == 0) }
}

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

    @Test("Open transactions and global settings of the two engines are independent")
    func independentState() async throws {
        guard let system = dlopen(systemLibrary, RTLD_NOW | RTLD_LOCAL) else {
            print("isolated engine: no \(systemLibrary) to load next to the vendored engine")
            return
        }
        defer { dlclose(system) }
        let directory = try SQLiteTemporaryDirectory()
        // Never one file for both: each SQLite copy tracks its POSIX locks on its own.
        let other = try SystemConnection(library: system, path: directory.file("system.sqlite"))
        let database = try await SQLiteDatabase.open(.rollbackStore(path: directory.file("own.sqlite")), migrations: [])

        // Our commit goes through while the system engine holds a write transaction.
        try other.run("CREATE TABLE note(id INTEGER PRIMARY KEY); BEGIN IMMEDIATE; INSERT INTO note VALUES (1)")
        try await database.write { tx throws(SQLiteError) in
            try tx.execute("CREATE TABLE note(id INTEGER PRIMARY KEY) STRICT")
            try tx.execute("INSERT INTO note VALUES (1), (2)")
        }
        #expect(try other.run("SELECT count(*) FROM note") == "1")
        try other.run("ROLLBACK")
        #expect(try other.run("SELECT count(*) FROM note") == "0")

        // Our rollback leaves the transaction open in the system engine alone.
        try other.run("BEGIN IMMEDIATE; INSERT INTO note VALUES (7)")
        await #expect(throws: SQLiteError.self) {
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("DELETE FROM note")
                try tx.execute("INSERT INTO missing VALUES (1)")
            }
        }
        try other.run("COMMIT")
        #expect(try other.run("SELECT id FROM note") == "7")
        let own = try await database.read { tx throws(SQLiteError) in
            try tx.query("SELECT count(*), sqlite_version() FROM note")
        }
        #expect(try own.first?.integer(0) == 2)
        #expect(try own.first?.text(1) == (try vendoredVersion()))
        #expect(try other.run("SELECT sqlite_version()") == libVersion(system, "sqlite3_libversion"))

        // The soft heap limit is one setting per engine copy; a negative value only reads it.
        let systemLimit = unsafeBitCast(
            try #require(dlsym(system, "sqlite3_soft_heap_limit64")), to: HeapLimit.self)
        let ownLimit = unsafeBitCast(
            try #require(dlsym(everywhere, "sqliteswift_sqlite3_soft_heap_limit64")), to: HeapLimit.self)
        let ownBefore = ownLimit(-1)
        let changed = Int64(1) << 40
        let systemBefore = systemLimit(changed)
        #expect(systemLimit(-1) == changed)
        #expect(ownLimit(-1) == ownBefore)
        #expect(ownBefore != changed)
        _ = systemLimit(systemBefore)

        other.close()
        await database.close()
    }
}
#endif
