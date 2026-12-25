// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLiteSwift
import SQLiteSwiftChangesets
import SQLiteSwiftTesting
import Testing

@Suite("Changesets without the trait")
struct ChangesetValueTests {
    @Test("Availability follows the trait")
    func availability() {
        #if SQLiteChangesets
        #expect(SQLiteChangesets.isAvailable)
        #else
        #expect(!SQLiteChangesets.isAvailable)
        #endif
    }

    @Test("A changeset survives encoding")
    func codable() throws {
        let changeset = SQLiteChangeset(
            bytes: [0, 1, 255], tables: [.init(name: "é", columns: ["id", "v"], primaryKey: ["id"])])
        let data = try JSONEncoder().encode(changeset)
        #expect(try JSONDecoder().decode(SQLiteChangeset.self, from: data) == changeset)
    }

    #if !SQLiteChangesets
    @Test("Capturing and applying fail with the reason, and the write rolls back")
    func unavailable() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("a.sqlite")),
            migrations: [SQLiteMigration(version: 1, name: "t", sql: "CREATE TABLE t (id INTEGER PRIMARY KEY) STRICT")])
        let capture = await #expect(throws: SQLiteError.self) {
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("INSERT INTO t VALUES (1)")
                _ = try tx.capturingChanges(to: ["t"]) { () throws(SQLiteError) in }
            }
        }
        #expect(capture?.code == .invalidConfiguration)
        let apply = await #expect(throws: SQLiteError.self) {
            try await database.write { tx throws(SQLiteError) in
                _ = try tx.apply(SQLiteChangeset(bytes: [], tables: []))
            }
        }
        #expect(apply?.code == .invalidConfiguration)
        let count = try await database.read { tx throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM t") }
        #expect(count == .integer(0))
        await database.close()
    }
    #endif
}

#if SQLiteChangesets
private let schema = """
    CREATE TABLE documents (id INTEGER PRIMARY KEY, body BLOB NOT NULL CHECK (json_valid(body, 8)),
        status TEXT GENERATED ALWAYS AS (body ->> '$.status') VIRTUAL, note TEXT) STRICT;
    CREATE INDEX documents_status ON documents(status);
    CREATE TABLE kv (map BLOB NOT NULL, key BLOB NOT NULL, payload TEXT, PRIMARY KEY (map, key)) STRICT, WITHOUT ROWID;
    CREATE TABLE uploads (id INTEGER PRIMARY KEY, state TEXT NOT NULL);
    CREATE TABLE chunks (id INTEGER PRIMARY KEY, upload INTEGER NOT NULL REFERENCES uploads(id) ON DELETE CASCADE,
        data BLOB NOT NULL);
    CREATE TABLE names (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
    CREATE TABLE no_key (note TEXT);
    CREATE TABLE loose_key (a TEXT, b TEXT NOT NULL, PRIMARY KEY (a, b));
    CREATE TABLE descending (id INTEGER PRIMARY KEY DESC, v TEXT);
    CREATE VIRTUAL TABLE search USING fts5(body);
    CREATE VIEW everything AS SELECT id FROM documents;
    """
private let tables: [SQLiteIdentifier] = ["documents", "kv", "uploads", "chunks", "names"]

/// A source and a target with the same schema.
private final class Pair: Sendable {
    let directory: SQLiteTemporaryDirectory
    let source: SQLiteDatabase
    let target: SQLiteDatabase

    init(target other: String = schema) async throws {
        directory = try SQLiteTemporaryDirectory()
        source = try await Self.open(directory.file("source.sqlite"), schema)
        target = try await Self.open(directory.file("target.sqlite"), other)
    }

    static func open(_ path: String, _ sql: String) async throws -> SQLiteDatabase {
        try await SQLiteDatabase.open(
            SQLiteConfiguration(path: path), migrations: [SQLiteMigration(version: 1, name: "schema", sql: sql)])
    }

    func close() async {
        await source.close()
        await target.close()
    }

    /// Captures a script on the source.
    func capture(_ sql: String, _ names: [SQLiteIdentifier] = tables) async throws -> SQLiteChangeset {
        try await source.write { tx throws(SQLiteError) in
            try tx.capturingChanges(to: names) { () throws(SQLiteError) in try tx.executeScript(sql) }.changeset
        }
    }

    /// Runs the same script on both, outside any capture.
    func both(_ sql: String) async throws {
        try await source.write { tx throws(SQLiteError) in try tx.executeScript(sql) }
        try await target.write { tx throws(SQLiteError) in try tx.executeScript(sql) }
    }

    @discardableResult
    func apply(_ changeset: SQLiteChangeset) async throws -> SQLiteChangesetResult {
        try await target.write { tx throws(SQLiteError) in try tx.apply(changeset) }
    }

    /// The error of a refused apply, which must leave the target as it was.
    func refusal(
        _ changeset: SQLiteChangeset,
        _ decide: @escaping @Sendable (SQLiteChangesetConflict) throws(SQLiteError) -> SQLiteChangesetResolution = {
            (_) throws(SQLiteError) in .abort
        }
    ) async throws -> SQLiteError? {
        let before = try await rows(target)
        // The transaction itself commits, so only the changeset's own undo protects the target.
        let error = try await target.write { tx throws(SQLiteError) -> SQLiteError? in
            do throws(SQLiteError) {
                _ = try tx.apply(changeset, onConflict: decide)
                return nil
            } catch {
                return error
            }
        }
        #expect(try await rows(target) == before)
        return error
    }

    func rows(_ database: SQLiteDatabase) async throws -> [[SQLiteRawRow]] {
        try await database.read { tx throws(SQLiteError) in
            var result: [[SQLiteRawRow]] = []
            for table in tables {
                result.append(try tx.queryRaw("SELECT * FROM \(table.quoted()) ORDER BY 1, 2"))
            }
            return result
        }
    }

    func isSame() async throws -> Bool { try await rows(source) == rows(target) }
}

@Suite("Changesets")
struct ChangesetTests {
    @Test("Inserts, updates and deletes arrive exactly, generated columns included")
    func roundTrip() async throws {
        let pair = try await Pair()
        try await pair.both("""
            INSERT INTO documents (id, body, note) VALUES (1, jsonb('{"status":"old"}'), 'a'), (2, jsonb('{}'), NULL);
            INSERT INTO kv VALUES (x'a0', x'', 'gone');
            """)
        let changeset = try await pair.capture("""
            UPDATE documents SET body = jsonb('{"status":"new","n":0.10}') WHERE id = 1;
            DELETE FROM documents WHERE id = 2;
            INSERT INTO documents (id, body, note) VALUES (9223372036854775807, jsonb('[]'), 'e' || char(769));
            DELETE FROM kv;
            INSERT INTO kv VALUES (x'a0', x'00', NULL), (x'b0', x'00', '');
            """)
        #expect(!changeset.isEmpty)
        #expect(changeset.tables[0] == .init(name: "documents", columns: ["id", "body", "note"], primaryKey: ["id"]))
        #expect(try await pair.apply(changeset) == SQLiteChangesetResult())
        #expect(try await pair.isSame())
        let status = try await pair.target.read { tx throws(SQLiteError) in
            try tx.scalar("SELECT id FROM documents WHERE status = 'new'")
        }
        #expect(status == .integer(1))
        await pair.close()
    }

    @Test("A statement cached before the capture is captured too, also a DELETE without WHERE")
    func cachedStatement() async throws {
        let pair = try await Pair()
        try await pair.both("INSERT INTO names VALUES (1, 'a'), (2, 'b')")
        let changeset = try await pair.source.write { tx throws(SQLiteError) in
            // Prepared and cached without a session.
            try tx.execute("DELETE FROM names")
            try tx.execute("INSERT INTO names VALUES (1, 'a'), (2, 'b')")
            return try tx.capturingChanges(to: ["names"]) { () throws(SQLiteError) in
                try tx.execute("DELETE FROM names")
            }.changeset
        }
        #expect(!changeset.isEmpty)
        try await pair.apply(changeset)
        #expect(try await pair.isSame())
        await pair.close()
    }

    @Test("Changes that cancel out, and changes undone by a savepoint, leave nothing")
    func netChanges() async throws {
        let pair = try await Pair()
        let changeset = try await pair.capture("""
            INSERT INTO names VALUES (1, 'a'); DELETE FROM names WHERE id = 1;
            SAVEPOINT s; INSERT INTO names VALUES (2, 'b'); ROLLBACK TO s; RELEASE s;
            """)
        #expect(changeset.isEmpty)
        #expect(changeset.tables.count == tables.count)
        #expect(try await pair.apply(changeset) == SQLiteChangesetResult())
        await pair.close()
    }

    @Test("Cascaded deletes and incremental BLOB writes are captured and don't conflict")
    func cascadeAndBlob() async throws {
        let pair = try await Pair()
        try await pair.both("""
            INSERT INTO uploads VALUES (1, 'old'), (2, 'new');
            INSERT INTO chunks VALUES (1, 1, x'01'), (2, 1, x'02'), (3, 2, zeroblob(4));
            """)
        let changeset = try await pair.source.write { tx throws(SQLiteError) in
            try tx.capturingChanges(to: tables) { () throws(SQLiteError) in
                try tx.execute("DELETE FROM uploads WHERE id = 1")
                _ = try tx.withBlob(table: "chunks", column: "data", rowID: 3, writable: true) {
                    blob throws(SQLiteError) in try blob.write([7, 8], at: 1)
                }
            }.changeset
        }
        try await pair.apply(changeset)
        #expect(try await pair.isSame())
        #expect(try await pair.rows(pair.target)[3].map(\.values) == [[.integer(3), .integer(2), .blob([0, 7, 8, 0])]])
        await pair.close()
    }

    @Test("Tables whose rows SQLite would leave out silently are refused", arguments: [
        "no_key", "loose_key", "descending", "search", "search_data", "everything", "sqlite_schema", "missing",
    ])
    func refusedTables(_ name: String) async throws {
        let pair = try await Pair()
        let error = await #expect(throws: SQLiteError.self) {
            _ = try await pair.capture("INSERT INTO names VALUES (1, 'a')", ["names", SQLiteIdentifier(name)])
        }
        #expect(error?.code == .invalidArgument)
        #expect(try await pair.isSame())  // the write rolled back
        await pair.close()
    }

    @Test("Schema drift is refused before anything is applied", arguments: [
        ("CREATE TABLE names (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, extra TEXT)", "another column"),
        ("CREATE TABLE names (id INTEGER PRIMARY KEY, title TEXT NOT NULL UNIQUE)", "a renamed column"),
        ("CREATE TABLE names (id INTEGER NOT NULL, name TEXT NOT NULL, PRIMARY KEY (id, name))", "another key"),
        ("CREATE TABLE other (id INTEGER PRIMARY KEY)", "a missing table"),
    ])
    func schemaDrift(_ sql: String, _ what: String) async throws {
        let pair = try await Pair(target: sql)
        let changeset = try await pair.capture("INSERT INTO names VALUES (1, 'a')", ["names"])
        let error = await #expect(throws: SQLiteError.self) { try await pair.apply(changeset) }
        #expect(error?.code == .schemaMismatch, "\(what)")
        await pair.close()
    }

    @Test("A schema change inside a capture is refused")
    func schemaChange() async throws {
        let pair = try await Pair()
        let error = await #expect(throws: SQLiteError.self) {
            _ = try await pair.capture("ALTER TABLE names ADD COLUMN extra TEXT; INSERT INTO names VALUES (1, 'a', 'b')")
        }
        #expect(error?.code == .schemaMismatch)
        await pair.close()
    }

    @Test("Every kind of conflict aborts by default and leaves the target unchanged")
    func conflictsAbort() async throws {
        let pair = try await Pair()
        try await pair.both("INSERT INTO names VALUES (1, 'a'), (2, 'b')")
        let update = try await pair.capture("UPDATE names SET name = 'z' WHERE id = 1")
        let delete = try await pair.capture("DELETE FROM names WHERE id = 2")
        let insert = try await pair.capture("INSERT INTO names VALUES (3, 'c'), (4, 'd')")
        try await pair.target.write { tx throws(SQLiteError) in
            try tx.executeScript("UPDATE names SET name = 'other' WHERE id = 1; DELETE FROM names WHERE id = 2; INSERT INTO names VALUES (4, 'mine')")
        }
        for (changeset, kind) in [(update, "differentValues"), (delete, "notFound"), (insert, "alreadyExists")] {
            let error = try await pair.refusal(changeset)
            #expect(error?.code == .changesetConflict)
            #expect(error?.reason?.contains(kind) == true, "\(String(describing: error))")
        }
        let unique = try await pair.capture("INSERT INTO names VALUES (5, 'mine')")
        #expect(try await pair.refusal(unique)?.reason?.contains("constraint") == true)
        await pair.close()
    }

    @Test("The closure sees both sides of a conflict and decides per change")
    func resolutions() async throws {
        let pair = try await Pair()
        try await pair.both("INSERT INTO names VALUES (1, 'a'), (2, 'b')")
        let changeset = try await pair.capture("UPDATE names SET name = name || '!'")
        try await pair.target.write { tx throws(SQLiteError) in
            try tx.executeScript("UPDATE names SET name = 'mine' WHERE id = 1; UPDATE names SET name = 'theirs' WHERE id = 2")
        }
        let seen = SQLiteTestBox<[SQLiteChangesetConflict]>([])
        let result = try await pair.target.write { tx throws(SQLiteError) in
            try tx.apply(changeset) { conflict throws(SQLiteError) in
                seen.update { $0.append(conflict) }
                return conflict.primaryKey == [.integer(1)] ? .skip : .replace
            }
        }
        #expect(result == SQLiteChangesetResult(skipped: 1, replaced: 1))
        let first = try #require(seen.value.first { $0.primaryKey == [.integer(1)] })
        #expect(first.kind == .differentValues && first.operation == .update && first.table == "names")
        #expect(first.old == [.integer(1), .text(Array("a".utf8))])
        #expect(first.new == [nil, .text(Array("a!".utf8))])
        #expect(first.current == [.integer(1), .text(Array("mine".utf8))])
        let names = try await pair.target.read { tx throws(SQLiteError) in
            try tx.query("SELECT name FROM names ORDER BY id").map { row throws(SQLiteError) in try row.text(0) }
        }
        #expect(names == ["mine", "b!"])
        await pair.close()
    }

    @Test("Replacing what can't be replaced, and an error from the closure, undo everything")
    func closureFailures() async throws {
        let pair = try await Pair()
        try await pair.source.write { tx throws(SQLiteError) in try tx.execute("INSERT INTO names VALUES (1, 'a')") }
        let changeset = try await pair.capture("INSERT INTO names VALUES (0, 'first'); DELETE FROM names WHERE id = 1")
        #expect(try await pair.refusal(changeset) { (_) throws(SQLiteError) in .replace }?.code == .misuse)
        let thrown = try await pair.refusal(changeset) { (_) throws(SQLiteError) in throw .invalidArgument("mine") }
        #expect(thrown == .invalidArgument("mine"))
        await pair.close()
    }

    @Test("A changeset that would break a foreign key is refused, whatever the closure says")
    func foreignKeys() async throws {
        let pair = try await Pair()
        try await pair.source.write { tx throws(SQLiteError) in try tx.execute("INSERT INTO uploads VALUES (1, 'x')") }
        let changeset = try await pair.capture("INSERT INTO chunks VALUES (1, 1, x'01')")
        let error = try await pair.refusal(changeset) { (_) throws(SQLiteError) in .skip }
        #expect(error?.code == .changesetConflict)
        #expect(error?.reason?.contains("foreign-key") == true)
        await pair.close()
    }

    @Test("Bytes that aren't a changeset, or name an undeclared table, are refused")
    func invalidBytes() async throws {
        let pair = try await Pair()
        let good = try await pair.capture("INSERT INTO names VALUES (1, 'a'), (2, 'b'); INSERT INTO uploads VALUES (1, 'x')")
        for bytes in [[1, 2, 3], Array(good.bytes.dropLast(3)), [0x50] + good.bytes.dropFirst()] as [[UInt8]] {
            let error = try await pair.refusal(SQLiteChangeset(bytes: bytes, tables: good.tables))
            #expect(error != nil)
        }
        let undeclared = SQLiteChangeset(bytes: good.bytes, tables: good.tables.filter { $0.name != "uploads" })
        #expect(try await pair.refusal(undeclared)?.code == .schemaMismatch)
        await pair.close()
    }

    @Test("Both need a write transaction, and a capture has a size limit")
    func limits() async throws {
        let pair = try await Pair()
        let changeset = try await pair.capture("INSERT INTO names VALUES (1, 'a')")
        let reading = await #expect(throws: SQLiteError.self) {
            _ = try await pair.target.read { tx throws(SQLiteError) in try tx.apply(changeset) }
        }
        #expect(reading?.code == .readOnly)
        let capturing = await #expect(throws: SQLiteError.self) {
            _ = try await pair.source.read { tx throws(SQLiteError) in
                try tx.capturingChanges(to: ["names"]) { () throws(SQLiteError) in }.changeset
            }
        }
        #expect(capturing?.code == .readOnly)
        let large = await #expect(throws: SQLiteError.self) {
            _ = try await pair.source.write { tx throws(SQLiteError) in
                try tx.capturingChanges(to: ["chunks", "uploads"], maxBytes: 1000) { () throws(SQLiteError) in
                    try tx.executeScript("INSERT INTO uploads VALUES (1, 'x'); INSERT INTO chunks VALUES (1, 1, randomblob(2000))")
                }.changeset
            }
        }
        #expect(large?.code == .resultTooLarge)
        await pair.close()
    }

    @Test("An apply that runs out of its budget changes nothing")
    func budget() async throws {
        let pair = try await Pair()
        let changeset = try await pair.capture("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000)
            INSERT INTO names SELECT i, 'name ' || i FROM n
            """)
        let error = await #expect(throws: SQLiteError.self) {
            try await pair.target.write(limits: SQLiteOperationLimits(maxInstructions: 20_000)) { tx throws(SQLiteError) in
                _ = try tx.apply(changeset)
            }
        }
        #expect(error?.code == .instructionLimitExceeded)
        #expect(try await pair.rows(pair.target).allSatisfy(\.isEmpty))
        try await pair.apply(changeset)
        #expect(try await pair.isSame())
        await pair.close()
    }

    @Test("Random batches, applied one by one, keep the target equal", arguments: [1, 2, 3] as [UInt64])
    func randomBatches(_ seed: UInt64) async throws {
        let pair = try await Pair()
        var state = seed &* 0x9E37_79B9_7F4A_7C15
        func random(_ bound: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(bound))
        }
        for batch in 0..<25 {
            var script = ""
            for step in 0..<20 {
                let id = random(12), value = "'v\(batch)-\(step)'"
                switch random(4) {
                case 0: script += "INSERT OR REPLACE INTO names VALUES (\(id), \(value));"
                case 1: script += "UPDATE names SET name = \(value) WHERE id = \(id);"
                case 2: script += "DELETE FROM names WHERE id = \(id);"
                default: script += "INSERT OR REPLACE INTO kv VALUES (x'0\(id % 10)', x'0\(random(3))', \(value));"
                }
            }
            #expect(try await pair.apply(pair.capture(script)) == SQLiteChangesetResult())
            #expect(try await pair.isSame())
        }
        await pair.close()
    }
}

/// A value shared with a transaction closure.
private final class SQLiteTestBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
#endif
