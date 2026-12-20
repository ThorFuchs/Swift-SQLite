// SPDX-License-Identifier: Apache-2.0

@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing

// A disposable, dependency-free witness for key-value persistence on raw transactions:
// one STRICT, WITHOUT ROWID table with an explicit map identity, an exact BLOB key and
// a non-null TEXT payload (JSON text, validated by the consumer, never by the engine).
// The schema lives only in this test; the engine ships no key-value schema.

private let entriesV1 = SQLiteMigration(version: 1, name: "entries", sql: """
    CREATE TABLE kv_entries (
        map_id BLOB NOT NULL,
        key BLOB NOT NULL,
        payload TEXT NOT NULL,
        PRIMARY KEY (map_id, key)
    ) STRICT, WITHOUT ROWID;
    """)
/// The consumer's codec version, added later to show a migration keeps every byte.
private let entriesV2 = SQLiteMigration(version: 2, name: "codec", sql: """
    ALTER TABLE kv_entries ADD COLUMN codec INTEGER NOT NULL DEFAULT 1;
    """)
private let fixtureMigrations = [entriesV1, entriesV2]

private let mapA: [UInt8] = Array(repeating: 0xA0, count: 16)
private let mapB: [UInt8] = Array(repeating: 0xB0, count: 16)

private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

/// Insert-only: a present key is a constraint error, never an overwrite.
private func insert(_ tx: SQLiteTransaction, _ map: [UInt8], _ key: [UInt8], _ payload: [UInt8]) throws(SQLiteError) {
    try tx.executeRaw(
        "INSERT INTO kv_entries (map_id, key, payload) VALUES (?, ?, ?)", [.blob(map), .blob(key), .text(payload)])
}

/// Explicit UPSERT: updates the row in place when the key is present.
private func upsert(_ tx: SQLiteTransaction, _ map: [UInt8], _ key: [UInt8], _ payload: [UInt8]) throws(SQLiteError) {
    try tx.executeRaw("""
        INSERT INTO kv_entries (map_id, key, payload) VALUES (?, ?, ?)
        ON CONFLICT (map_id, key) DO UPDATE SET payload = excluded.payload
        """, [.blob(map), .blob(key), .text(payload)])
}

/// The stored payload exactly as SQLite holds it, or `nil` when there is no row.
private func get(_ tx: SQLiteTransaction, _ map: [UInt8], _ key: [UInt8]) throws(SQLiteError) -> SQLiteRawValue? {
    try tx.queryRaw(
        "SELECT payload FROM kv_entries WHERE map_id = ? AND key = ?", [.blob(map), .blob(key)]
    ).first?[0]
}

private func keys(_ tx: SQLiteTransaction, _ map: [UInt8]) throws(SQLiteError) -> [[UInt8]] {
    try tx.queryRaw("SELECT key FROM kv_entries WHERE map_id = ? ORDER BY key", [.blob(map)]).map { row in
        guard case .blob(let key) = row[0] else { return [] }
        return key
    }
}

private func withFixture<T>(
    configure: (inout SQLiteConfiguration) -> Void = { _ in },
    _ body: (SQLiteDatabase, SQLiteTemporaryDirectory) async throws -> T
) async throws -> T {
    try await withDatabase(migrations: fixtureMigrations, configure: configure, body)
}

@Suite("K2: native key-value witness on raw transactions", .tags(.durability), .timeLimit(.minutes(2)))
struct KeyValueFixtureTests {
    // MARK: Exact bytes

    @Test("Keys and payloads keep their exact bytes: Unicode spellings, embedded NUL, empty values")
    func exactBytes() async throws {
        let nfc: [UInt8] = [0xC3, 0xA9]           // "é", precomposed
        let nfd: [UInt8] = [0x65, 0xCC, 0x81]     // "e" + combining acute
        try await withFixture { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                try insert(tx, mapA, nfc, [0x22] + nfc + [0x22])
                try insert(tx, mapA, nfd, [0x22] + nfd + [0x22])
                try insert(tx, mapA, [0x61, 0x00, 0x62], bytes("1"))       // NUL inside a key
                try insert(tx, mapA, [0x61], bytes("2"))
                try insert(tx, mapA, [], bytes("3"))                       // the empty key
                try insert(tx, mapA, bytes("nul"), [0x61, 0x00, 0x62])     // NUL inside TEXT
            }
            try await database.read { (tx) throws(SQLiteError) in
                // Canonically equivalent spellings are different keys with different payloads.
                #expect(try get(tx, mapA, nfc) == .text([0x22] + nfc + [0x22]))
                #expect(try get(tx, mapA, nfd) == .text([0x22] + nfd + [0x22]))
                #expect(String(decoding: nfc, as: UTF8.self) == String(decoding: nfd, as: UTF8.self))  // Swift says equal…
                #expect(try tx.scalar(                                                                 // …SQL compares bytes
                    "SELECT count(*) FROM kv_entries WHERE payload = ?", [.text(String(decoding: [0x22] + nfd + [0x22], as: UTF8.self))]
                ) == .integer(1))

                #expect(try get(tx, mapA, [0x61, 0x00, 0x62]) == .text(bytes("1")))
                #expect(try get(tx, mapA, [0x61]) == .text(bytes("2")))
                #expect(try get(tx, mapA, []) == .text(bytes("3")))
                #expect(try get(tx, mapA, bytes("nul")) == .text([0x61, 0x00, 0x62]))
                // SQL length() counts characters up to the NUL; the byte length and the raw bytes don't stop there.
                let lengths = try tx.queryRaw(
                    "SELECT length(payload), length(CAST(payload AS BLOB)), typeof(key) FROM kv_entries WHERE key = ?",
                    [.blob(bytes("nul"))])
                #expect(lengths.first?.values == [.integer(1), .integer(3), .text(bytes("blob"))])
                #expect(try tx.scalar("SELECT typeof(key) FROM kv_entries WHERE key = ?", [.blob([])]) == .text("blob"))
            }
        }
    }

    @Test("Keys order by bytes (shorter prefix first), and maps are isolated")
    func orderingAndIsolation() async throws {
        let unordered: [[UInt8]] = [[0xFF], [0x01, 0x00], [], [0x80], [0x00], [0x01], [0x7F, 0xFF]]
        try await withFixture { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                for key in unordered { try insert(tx, mapA, key, bytes("\"a\"")) }
                try insert(tx, mapB, [0x01], bytes("\"b\""))
            }
            try await database.read { (tx) throws(SQLiteError) in
                let expected = unordered.sorted { $0.lexicographicallyPrecedes($1) }
                #expect(try keys(tx, mapA) == expected)
                #expect(try keys(tx, mapB) == [[0x01]])
                #expect(try get(tx, mapA, [0x01]) == .text(bytes("\"a\"")))
                #expect(try get(tx, mapB, [0x01]) == .text(bytes("\"b\"")))
                #expect(try get(tx, mapB, [0x00]) == nil)
            }
            try await database.write { (tx) throws(SQLiteError) in
                try tx.executeRaw("DELETE FROM kv_entries WHERE map_id = ?", [.blob(mapA)])
            }
            try await database.read { (tx) throws(SQLiteError) in
                #expect(try keys(tx, mapA).isEmpty)
                #expect(try keys(tx, mapB) == [[0x01]])                     // the other map is untouched
            }
        }
    }

    // MARK: Null, missing and the payload column

    @Test("No row, JSON null, an empty JSON string and empty TEXT are distinct; SQL NULL is refused")
    func nullAndMissing() async throws {
        try await withFixture { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                try insert(tx, mapA, bytes("null"), bytes("null"))
                try insert(tx, mapA, bytes("empty-string"), bytes("\"\""))
                try insert(tx, mapA, bytes("empty-text"), [])
            }
            let null = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.executeRaw(
                        "INSERT INTO kv_entries (map_id, key, payload) VALUES (?, ?, ?)",
                        [.blob(mapA), .blob(bytes("sql-null")), .null])
                }
            }
            #expect(details(null, .constraint)?.code.rawValue == 1299)     // SQLITE_CONSTRAINT_NOTNULL
            try await database.read { (tx) throws(SQLiteError) in
                #expect(try get(tx, mapA, bytes("missing")) == nil)
                #expect(try get(tx, mapA, bytes("null")) == .text(bytes("null")))
                #expect(try get(tx, mapA, bytes("empty-string")) == .text(bytes("\"\"")))
                #expect(try get(tx, mapA, bytes("empty-text")) == .text([]))   // not NULL, not valid JSON
                #expect(try get(tx, mapA, bytes("sql-null")) == nil)
                #expect(try tx.scalar("SELECT count(*) FROM kv_entries WHERE payload IS NULL") == .integer(0))
            }
        }
    }

    @Test("STRICT refuses a BLOB payload; bytes are stored as given, never normalized or converted to JSONB")
    func payloadIsTextAsGiven() async throws {
        let spaced = bytes("{ \"b\" : 1,\n  \"a\" : [ ] }")
        let invalidUTF8: [UInt8] = [0x22, 0xFF, 0xFE, 0x22]
        try await withFixture { database, _ in
            let blob = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.executeRaw(
                        "INSERT INTO kv_entries (map_id, key, payload) VALUES (?, ?, ?)",
                        [.blob(mapA), .blob(bytes("blob")), .blob(bytes("{}"))])
                }
            }
            #expect(details(blob, .constraint)?.code.rawValue == 3091)     // SQLITE_CONSTRAINT_DATATYPE
            try await database.write { (tx) throws(SQLiteError) in
                try insert(tx, mapA, bytes("spaced"), spaced)
                try insert(tx, mapA, bytes("invalid"), invalidUTF8)       // the consumer validates UTF-8
            }
            try await database.read { (tx) throws(SQLiteError) in
                #expect(try get(tx, mapA, bytes("spaced")) == .text(spaced))
                #expect(try get(tx, mapA, bytes("invalid")) == .text(invalidUTF8))
                let kinds = try tx.queryRaw(
                    "SELECT DISTINCT typeof(payload) FROM kv_entries").map(\.values)
                #expect(kinds == [[.text(bytes("text"))]])
                #expect(try tx.scalar("SELECT json_valid(payload) FROM kv_entries WHERE key = ?", [.blob(bytes("spaced"))])
                    == .integer(1))
                // json_valid() accepts invalid UTF-8 inside a string: it is no UTF-8 check.
                #expect(try tx.scalar("SELECT json_valid(payload) FROM kv_entries WHERE key = ?", [.blob(bytes("invalid"))])
                    == .integer(1))
            }
        }
    }

    // MARK: Operations

    @Test("Insert-only refuses a duplicate; update-only changes nothing for a missing key")
    func insertOnlyAndUpdateOnly() async throws {
        try await withFixture { database, _ in
            try await database.write { (tx) throws(SQLiteError) in try insert(tx, mapA, [0x01], bytes("1")) }
            let duplicate = await caught {
                try await database.write { (tx) throws(SQLiteError) in try insert(tx, mapA, [0x01], bytes("2")) }
            }
            #expect(details(duplicate, .constraint)?.code.rawValue == 1555)  // SQLITE_CONSTRAINT_PRIMARYKEY
            let changes = try await database.write { (tx) throws(SQLiteError) in
                try tx.executeRaw(
                    "UPDATE kv_entries SET payload = ? WHERE map_id = ? AND key = ?",
                    [.text(bytes("9")), .blob(mapA), .blob([0x02])])
            }
            #expect(changes.changedRows == 0)
            try await database.read { (tx) throws(SQLiteError) in
                #expect(try get(tx, mapA, [0x01]) == .text(bytes("1")))      // the first value stays
                #expect(try get(tx, mapA, [0x02]) == nil)                     // nothing was created
            }
        }
    }

    @Test("UPSERT updates in place: no delete and no second insert")
    func upsertInPlace() async throws {
        try await withFixture { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("CREATE TEMP TABLE audit (op TEXT NOT NULL)")
                try tx.execute("CREATE TEMP TRIGGER kv_ins AFTER INSERT ON kv_entries BEGIN INSERT INTO audit VALUES ('insert'); END")
                try tx.execute("CREATE TEMP TRIGGER kv_upd AFTER UPDATE ON kv_entries BEGIN INSERT INTO audit VALUES ('update'); END")
                try tx.execute("CREATE TEMP TRIGGER kv_del AFTER DELETE ON kv_entries BEGIN INSERT INTO audit VALUES ('delete'); END")
                try upsert(tx, mapA, [0x01], bytes("1"))                     // new: an insert
                try upsert(tx, mapA, [0x01], bytes("2"))                     // present: an update
                let ops = try tx.query("SELECT op FROM audit ORDER BY rowid").map { (row) throws(SQLiteError) in try row.text(0) }
                #expect(ops == ["insert", "update"])
                #expect(try get(tx, mapA, [0x01]) == .text(bytes("2")))
                try tx.execute("DROP TABLE audit")
            }
        }
    }

    @Test("Remove reports the prior value, and nothing when the key was absent")
    func removeWithPriorPresence() async throws {
        try await withFixture { database, _ in
            let remove: @Sendable (SQLiteTransaction) throws(SQLiteError) -> [SQLiteRawRow] = { tx throws(SQLiteError) in
                try tx.queryRaw(
                    "DELETE FROM kv_entries WHERE map_id = ? AND key = ? RETURNING payload", [.blob(mapA), .blob([0x01])])
            }
            try await database.write { (tx) throws(SQLiteError) in try insert(tx, mapA, [0x01], bytes("\"x\"")) }
            let first = try await database.write(remove)
            #expect(first.map(\.values) == [[.text(bytes("\"x\""))]])
            let second = try await database.write(remove)
            #expect(second.isEmpty)
        }
    }

    @Test("A batch is atomic: a failure in the middle leaves nothing behind")
    func batchRollback() async throws {
        try await withFixture { database, _ in
            try await database.write { (tx) throws(SQLiteError) in try insert(tx, mapA, [0x02], bytes("old")) }
            let failure = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try insert(tx, mapA, [0x01], bytes("new"))
                    try upsert(tx, mapA, [0x02], bytes("changed"))
                    try insert(tx, mapA, [0x01], bytes("duplicate"))           // fails: the whole batch rolls back
                }
            }
            #expect(failure?.code == .constraint)
            let decided = try await database.writeOrRollback { (tx) throws(SQLiteError) -> SQLiteTransactionOutcome<Void> in
                try insert(tx, mapA, [0x03], bytes("dropped"))
                return .rollback(())                                          // an explicit decision to discard
            }
            _ = decided
            try await database.read { (tx) throws(SQLiteError) in
                #expect(try keys(tx, mapA) == [[0x02]])
                #expect(try get(tx, mapA, [0x02]) == .text(bytes("old")))
            }
        }
    }

    // MARK: Durability and evolution

    @Test("Every byte survives a close and reopen")
    func reopen() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let configuration = SQLiteConfiguration(path: directory.file("kv.sqlite"))
        let entries: [([UInt8], [UInt8])] = [([], bytes("null")), ([0x00], [0x61, 0x00]), ([0xFF], [0xFF]), (bytes("k"), [])]
        let first = try await SQLiteDatabase.open(configuration, migrations: fixtureMigrations)
        try await first.write { (tx) throws(SQLiteError) in
            for (key, payload) in entries { try insert(tx, mapA, key, payload) }
        }
        await first.close()
        let second = try await SQLiteDatabase.open(configuration, migrations: fixtureMigrations)
        let stored = try await second.read { (tx) throws(SQLiteError) in
            try tx.queryRaw("SELECT key, payload FROM kv_entries WHERE map_id = ? ORDER BY key", [.blob(mapA)]).map(\.values)
        }
        await second.close()
        let expected = entries.sorted { $0.0.lexicographicallyPrecedes($1.0) }.map { [SQLiteRawValue.blob($0.0), .text($0.1)] }
        #expect(stored == expected)
    }

    @Test("A migration adds the codec version and keeps every stored byte")
    func migration() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let configuration = SQLiteConfiguration(path: directory.file("kv.sqlite"))
        let before = try await SQLiteDatabase.open(configuration, migrations: [entriesV1])
        try await before.write { (tx) throws(SQLiteError) in
            try insert(tx, mapA, [0x00, 0x01], bytes("{\"v\":1}"))
            try insert(tx, mapA, [], [0x22, 0xFF, 0x22])
        }
        await before.close()
        let after = try await SQLiteDatabase.open(configuration, migrations: fixtureMigrations)
        let rows = try await after.read { (tx) throws(SQLiteError) in
            try tx.queryRaw("SELECT key, payload, codec FROM kv_entries ORDER BY key").map(\.values)
        }
        let strict = try await after.read { (tx) throws(SQLiteError) in
            try tx.query("SELECT strict, wr FROM pragma_table_list WHERE name = 'kv_entries'").first?.values
        }
        await after.close()
        #expect(rows == [
            [.blob([]), .text([0x22, 0xFF, 0x22]), .integer(1)],
            [.blob([0x00, 0x01]), .text(bytes("{\"v\":1}")), .integer(1)],
        ])
        #expect(strict == [.integer(1), .integer(1)])                         // still STRICT and WITHOUT ROWID
    }

    // MARK: Limits and uncertain commits

    @Test("Oversized values are refused before and inside SQLite, and reads stay within their budget")
    func resourceLimits() async throws {
        try await withFixture(configure: { $0.limits.hardMaxResultBytes = 4096; $0.limits.defaultMaxResultBytes = 4096 }) { database, _ in
            let bound = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try insert(tx, mapA, [0x01], Array(repeating: 0x61, count: 5000))
                }
            }
            #expect(bound?.code == .resultTooLarge)                            // refused while binding
            let built = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.executeRaw(
                        "INSERT INTO kv_entries (map_id, key, payload) VALUES (?, ?, hex(zeroblob(2500)))",
                        [.blob(mapA), .blob([0x02])])
                }
            }
            #expect(built?.code == .tooBig)                                    // 5000 hex digits: refused by SQLITE_LIMIT_LENGTH
            try await database.write { (tx) throws(SQLiteError) in
                for key in UInt8(0)..<10 { try insert(tx, mapA, [key], Array(repeating: 0x62, count: 1000)) }
            }
            let budget = await caught {
                try await database.read { (tx) throws(SQLiteError) in
                    try tx.queryRaw("SELECT payload FROM kv_entries", limits: SQLiteQueryLimits(maxBytes: 3000))
                }
            }
            #expect(budget?.code == .resultTooLarge)                           // never a truncated result
            let rows = await caught {
                try await database.read { (tx) throws(SQLiteError) in
                    try tx.queryRaw("SELECT key FROM kv_entries", limits: SQLiteQueryLimits(maxRows: 5))
                }
            }
            #expect(rows?.code == .rowLimitExceeded)
        }
    }

    @Test("An uncertain commit is reported, never retried: a fresh read decides")
    func uncertainCommit() async throws {
        try await withFixture { database, _ in
            let attempts = SQLiteLocked(0)
            let error = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    attempts.withLock { $0 += 1 }
                    try upsert(tx, mapA, [0x01], bytes("\"maybe\""))
                    tx.core.failNextCommitForTesting = true
                }
            }
            #expect(error?.code == .commitOutcomeUnknown)
            #expect(attempts.withLock { $0 } == 1)                             // the closure ran once
            let truth = try await database.read { (tx) throws(SQLiteError) in try get(tx, mapA, [0x01]) }
            #expect(truth == nil)                                              // here the commit hook rolled it back
            try await database.write { (tx) throws(SQLiteError) in try upsert(tx, mapA, [0x01], bytes("\"sure\"")) }
            #expect(try await database.read { (tx) throws(SQLiteError) in try get(tx, mapA, [0x01]) } == .text(bytes("\"sure\"")))
        }
    }
}
