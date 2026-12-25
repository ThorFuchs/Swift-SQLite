// SPDX-License-Identifier: Apache-2.0

#if SQLiteVector
import SQLiteSwift
import SQLiteSwiftTesting
import SQLiteSwiftVector
import Testing

/// What a search sees after writes (issue #66): exact search reads the rows themselves,
/// a quantized index is a copy that goes stale without an error.
@Suite("Vector search after writes", .timeLimit(.minutes(2)))
struct VectorStateTests {
    static let dimension = 8
    static let column = SQLiteVectorColumn(table: "docs", column: "emb", dimension: dimension)
    static let exact = "SELECT rowid FROM vector_full_scan('docs', 'emb', ?, 5) ORDER BY distance, rowid"
    static let quantized = "SELECT rowid FROM vector_quantize_scan('docs', 'emb', ?, 5) ORDER BY distance, rowid"

    func open(_ directory: SQLiteTemporaryDirectory) async throws -> SQLiteDatabase {
        var configuration = SQLiteConfiguration(path: directory.file("state.sqlite"))
        configuration.vectorColumns = [Self.column]
        return try await SQLiteDatabase.open(configuration, migrations: [
            SQLiteMigration(version: 1, name: "docs", sql: "CREATE TABLE docs (id INTEGER PRIMARY KEY, emb BLOB NOT NULL)")
        ])
    }

    /// A direction per ID: 1...8 point along one axis each, with a small shared part.
    static func vector(_ id: Int64, scale: Float = 1) -> [Float] {
        (0..<dimension).map { $0 == Int(id - 1) % dimension ? scale : 0.01 * scale }
    }

    static func value(_ id: Int64, scale: Float = 1) throws(SQLiteError) -> SQLiteValue {
        try SQLiteEmbedding(vector(id, scale: scale), for: column).sqliteValue
    }

    static func insert(_ tx: SQLiteTransaction, _ id: Int64, like other: Int64? = nil) throws(SQLiteError) {
        try tx.execute("INSERT INTO docs VALUES (?, ?)", [.integer(id), try value(other ?? id)])
    }

    static func ids(_ tx: SQLiteTransaction, _ sql: String, near id: Int64) throws(SQLiteError) -> [Int64] {
        try tx.query(sql, [try value(id)]).map { row throws(SQLiteError) in try row.integer(0) }
    }

    func nearest(_ database: SQLiteDatabase, _ id: Int64) async throws -> Int64? {
        try await database.read { tx throws(SQLiteError) in try Self.ids(tx, Self.exact, near: id).first }
    }

    @Test("Exact search follows inserts, updates, deletes, rollback and reopen")
    func exactFollowsWrites() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var database = try await open(directory)
        try await database.write { tx throws(SQLiteError) in for id in 1...4 { try Self.insert(tx, Int64(id)) } }
        #expect(try await nearest(database, 3) == 3)

        try await database.write { tx throws(SQLiteError) in
            try Self.insert(tx, 5)
            try tx.execute("UPDATE docs SET emb = ? WHERE id = 1", [try Self.value(6)])
            try tx.execute("DELETE FROM docs WHERE id = 3")
            // The writer sees its own changes before the commit.
            #expect(try Self.ids(tx, Self.exact, near: 6).first == 1)
        }
        #expect(try await nearest(database, 5) == 5)
        #expect(try await nearest(database, 6) == 1)
        let all = try await database.read { tx throws(SQLiteError) in try Self.ids(tx, Self.exact, near: 3) }
        #expect(Set(all) == [1, 2, 4, 5])

        _ = await #expect(throws: SQLiteError.self) {
            try await database.write { tx throws(SQLiteError) in
                try Self.insert(tx, 7)
                throw .invalidArgument("roll back")
            }
        }
        let afterRollback = try await database.read { tx throws(SQLiteError) in try Self.ids(tx, Self.exact, near: 7) }
        #expect(!afterRollback.contains(7))
        await database.close()

        database = try await open(directory)
        #expect(try await nearest(database, 6) == 1)
        await database.close()
    }

    @Test("An open read keeps its snapshot while a write commits")
    func snapshot() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        try await database.write { tx throws(SQLiteError) in for id in 1...3 { try Self.insert(tx, Int64(id)) } }
        let latch = SQLiteTestLatch()
        async let seen = database.read { tx throws(SQLiteError) in
            let before = try Self.ids(tx, Self.exact, near: 4)
            latch.markEntered()
            _ = latch.blockingWait()
            return (before, try Self.ids(tx, Self.exact, near: 4))
        }
        #expect(await latch.waitUntilEntered())
        try await database.write { tx throws(SQLiteError) in try Self.insert(tx, 4) }
        latch.open()
        let (before, during) = try await seen
        #expect(before == during && !during.contains(4))
        #expect(try await nearest(database, 4) == 4)
        await database.close()
    }

    @Test("A scan stops at its instruction budget")
    func budget() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        try await database.write { tx throws(SQLiteError) in
            for id in 1...5000 { try Self.insert(tx, Int64(id)) }
        }
        let error = await #expect(throws: SQLiteError.self) {
            _ = try await database.read(limits: SQLiteOperationLimits(maxInstructions: 5000)) { tx throws(SQLiteError) in
                try Self.ids(tx, Self.exact, near: 1)
            }
        }
        #expect(error?.code == .instructionLimitExceeded)
        #expect(try await nearest(database, 1) == 1)
        await database.close()
    }

    @Test("A quantized index misses later writes, without an error, until it is rebuilt")
    func quantizedGoesStale() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        let (stale, current, rebuilt) = try await database.write { tx throws(SQLiteError) in
            for id in 1...4 { try Self.insert(tx, Int64(id)) }
            _ = try tx.query("SELECT vector_quantize('docs', 'emb')")
            try Self.insert(tx, 5)
            try tx.execute("DELETE FROM docs WHERE id = 2")
            let stale = try Self.ids(tx, Self.quantized, near: 5)
            let current = try Self.ids(tx, Self.exact, near: 5)
            _ = try tx.query("SELECT vector_quantize('docs', 'emb')")
            return (stale, current, try Self.ids(tx, Self.quantized, near: 5))
        }
        #expect(Set(stale) == [1, 2, 3, 4])       // finds a deleted row, misses the new one
        #expect(Set(current) == [1, 3, 4, 5])
        #expect(Set(rebuilt) == [1, 3, 4, 5] && rebuilt.first == 5)
        await database.close()
    }

    /// SQLite-Vector keeps an index's scale on each connection and reads it only when the
    /// column is prepared at open. Readers that are open already keep the old one.
    @Test("Open readers search a new quantized index with old scales, without an error, until a reopen")
    func quantizedReaders() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var database = try await open(directory)
        func distances() async throws -> [Double] {
            try await database.read { tx throws(SQLiteError) in
                try tx.query("SELECT distance FROM vector_quantize_scan('docs', 'emb', ?, 8) ORDER BY rowid", [try Self.value(3)])
                    .map { row throws(SQLiteError) in try row.real(0) }
            }
        }
        try await database.write { tx throws(SQLiteError) in for id in 1...8 { try Self.insert(tx, Int64(id)) } }
        #expect(try await nearest(database, 3) == 3)  // a reader is open now
        try await database.write { tx throws(SQLiteError) in _ = try tx.query("SELECT vector_quantize('docs', 'emb')") }
        let open = try await distances()
        #expect(open.allSatisfy { $0 > 0.9 })          // even for the stored vector itself
        await database.close()

        database = try await self.open(directory)
        let reopened = try await distances()
        #expect(reopened[2] < 0.1)
        #expect(reopened.enumerated().allSatisfy { $0.offset == 2 || $0.element > 0.5 })
        #expect(try await nearest(database, 3) == 3)
        await database.close()
    }

    @Test("A rolled-back quantization leaves its scales on the writer")
    func quantizedRollback() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        @Sendable func distance(_ tx: SQLiteTransaction) throws(SQLiteError) -> Double {
            try tx.query("SELECT distance FROM vector_quantize_scan('docs', 'emb', ?, 8) WHERE rowid = 3", [try Self.value(3)])[0].real(0)
        }
        let before = try await database.write { tx throws(SQLiteError) in
            for id in 1...8 { try Self.insert(tx, Int64(id)) }
            _ = try tx.query("SELECT vector_quantize('docs', 'emb')")
            return try distance(tx)
        }
        _ = await #expect(throws: SQLiteError.self) {
            try await database.write { tx throws(SQLiteError) in
                for id in 1...8 { try tx.execute("UPDATE docs SET emb = ? WHERE id = ?", [try Self.value(Int64(id), scale: 100), .integer(Int64(id))]) }
                _ = try tx.query("SELECT vector_quantize('docs', 'emb')")
                throw .invalidArgument("roll back")
            }
        }
        let after = try await database.write { tx throws(SQLiteError) in try distance(tx) }
        #expect(before < 0.1)
        #expect(after > 0.5)
        await database.close()
    }

    /// SQLite-Vector tells the planner that a top-k scan costs almost nothing. With a plain
    /// JOIN and an indexed filter the planner may then repeat the scan for every matching
    /// row. CROSS JOIN fixes the order, so the scan runs once.
    @Test("CROSS JOIN keeps a top-k scan outermost when the joined table is filtered")
    func joinOrder() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        let plan = try await database.write { tx throws(SQLiteError) in
            try tx.execute("CREATE TABLE info (id INTEGER PRIMARY KEY, tier INTEGER NOT NULL)")
            try tx.execute("CREATE INDEX info_tier ON info(tier)")
            return try tx.query("""
                EXPLAIN QUERY PLAN
                SELECT i.id FROM vector_full_scan('docs', 'emb', ?, 5) AS v CROSS JOIN info AS i ON i.id = v.rowid
                WHERE i.tier = 7 ORDER BY v.distance, i.id
                """, [try Self.value(1)]).map { row throws(SQLiteError) in try row.text(3) }
        }
        #expect(plan.first?.hasPrefix("SCAN v") == true, "\(plan)")
        await database.close()
    }
}
#endif
