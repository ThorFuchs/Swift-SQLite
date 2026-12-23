// SPDX-License-Identifier: Apache-2.0
import Foundation
import SQLiteSwift
import Testing
#if canImport(JSON)
import JSON
#endif

/// Graphs A and B: the core without the trait.
@Suite struct CoreTests {
    /// Not compact, with escapes, a trailing newline and number spellings worth keeping.
    static let original = Array("{ \"n\" : 9007199254740993, \"p\":0.10,\r\n \"caf\\u00e9\":1, \"cafe\u{301}\":2 }\n".utf8)

    @Test("Original UTF-8 bytes in a BLOB are identical after close and reopen")
    func originalBytes() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "core.sqlite").path
        let migrations = [SQLiteMigration(version: 1, name: "payloads", sql: "CREATE TABLE payloads (id INTEGER PRIMARY KEY, original BLOB) STRICT")]
        let database = try await SQLiteDatabase.open(.init(path: path), migrations: migrations)
        try await database.write { (tx) throws(SQLiteError) in
            try tx.executeRaw("INSERT INTO payloads VALUES (1, ?), (2, NULL)", [.blob(Self.original)])
        }
        await database.close()

        let reopened = try await SQLiteDatabase.open(.init(path: path), migrations: migrations)
        let rows = try await reopened.read { (tx) throws(SQLiteError) in
            try tx.queryRaw("SELECT original FROM payloads ORDER BY id", []).map(\.values)
        }
        await reopened.close()
        #expect(rows == [[.blob(Self.original)], [.null]])
        #if canImport(JSON)
        // The application parses the bytes with its own Swift-JSON.
        let value = try JSON.parse(Self.original)
        #expect(value.objectValue?["n"] == .number(try JSONNumber(parsing: "9007199254740993")))
        #expect(value.objectValue?.count == 4)
        #endif
    }
}
