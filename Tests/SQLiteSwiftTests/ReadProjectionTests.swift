// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import Testing

// Q1 (#67): read-only SQL projections of arbitrary shape, mapped with the existing
// public API only. A projection is a plain value built from one row by position;
// it has no persistent identity, edit version or association, and nothing here
// touches SQLiteRecord.

/// The minimum reusable mapping: a value built from one row by position.
protocol RowProjection: Sendable {
    init(_ row: SQLiteRow) throws(SQLiteError)
}

extension SQLiteTransaction {
    /// Runs one read statement and maps every row, inside the caller's transaction.
    func project<P: RowProjection>(
        _ type: P.Type, _ sql: String, _ bindings: [SQLiteValue] = [], limits: SQLiteQueryLimits? = nil
    ) throws(SQLiteError) -> [P] {
        try query(sql, bindings, limits: limits).map { row throws(SQLiteError) in try P(row) }
    }
}

/// A small personal-scale corpus: authors, notes with dates, JSON metadata and FTS5.
let projectionMigrations = [
    SQLiteMigration(version: 1, name: "corpus", sql: """
        CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT NOT NULL) STRICT;
        CREATE TABLE notes (
            id INTEGER PRIMARY KEY,
            author_id INTEGER NOT NULL REFERENCES authors(id),
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            created_on TEXT NOT NULL CHECK (date(created_on) IS created_on),
            score REAL,
            meta TEXT CHECK (meta IS NULL OR json_valid(meta))
        ) STRICT;
        CREATE VIRTUAL TABLE notes_fts USING fts5(title, body, content='notes', content_rowid='id');
        INSERT INTO authors (id, name) VALUES (1, 'Ada'), (2, 'Bo'), (3, 'Cy');
        INSERT INTO notes (id, author_id, title, body, created_on, score, meta) VALUES
            (1, 1, 'Garden plan', 'tomatoes and beans in the garden', '2026-03-02', 4.5, '{"tags":["home","garden"],"pinned":true}'),
            (2, 1, 'Bike repair', 'chain and brakes', '2026-03-15', NULL, '{"tags":["bike"],"pinned":null}'),
            (3, 2, 'Garden tools', 'spade, rake, garden hose', '2026-04-01', 3.0, '{"tags":[]}'),
            (4, 2, 'Taxes', 'receipts for the year', '2026-04-01', 5.0, NULL),
            (5, 1, 'Garden harvest', 'beans', '2026-05-20', 4.5, '{"tags":["garden"]}');
        INSERT INTO notes_fts (rowid, title, body) SELECT id, title, body FROM notes;
        """)
]

func withCorpus<T>(_ body: (SQLiteDatabase) async throws -> T) async throws -> T {
    try await withDatabase(migrations: projectionMigrations) { database, _ in try await body(database) }
}

@Suite("Read projections (Q1)", .timeLimit(.minutes(2)))
struct ReadProjectionTests {
    struct NoteByAuthor: RowProjection, Equatable {
        var noteID: Int64, title: String, author: String
        init(_ row: SQLiteRow) throws(SQLiteError) {
            noteID = try row.integer(0); title = try row.text(1); author = try row.text(2)
        }
        init(_ noteID: Int64, _ title: String, _ author: String) { self.noteID = noteID; self.title = title; self.author = author }
    }

    @Test("An aliased join maps by position, with a total order")
    func aliasedJoin() async throws {
        let rows = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in
                try tx.project(NoteByAuthor.self, """
                    SELECT n.id AS note_id, n.title AS title, a.name AS author
                    FROM notes AS n JOIN authors AS a ON a.id = n.author_id
                    WHERE n.created_on >= ? ORDER BY a.name, n.created_on, n.id
                    """, ["2026-03-10"])
            }
        }
        #expect(rows == [NoteByAuthor(2, "Bike repair", "Ada"), NoteByAuthor(5, "Garden harvest", "Ada"),
                         NoteByAuthor(3, "Garden tools", "Bo"), NoteByAuthor(4, "Taxes", "Bo")])
    }

    struct AuthorTotals: RowProjection, Equatable {
        var author: String, notes: Int64, scored: Int64, total: Double, average: Double?
        init(_ row: SQLiteRow) throws(SQLiteError) {
            author = try row.text(0); notes = try row.integer(1); scored = try row.integer(2)
            total = try row.real(3)
            average = try row[4] == .null ? nil : row.real(4)
        }
    }

    @Test("A grouped aggregate keeps authors without notes and NULL averages")
    func groupedAggregate() async throws {
        let rows = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in
                try tx.project(AuthorTotals.self, """
                    SELECT a.name, count(n.id), count(n.score), total(n.score), avg(n.score)
                    FROM authors AS a LEFT JOIN notes AS n ON n.author_id = a.id
                    GROUP BY a.id ORDER BY count(n.id) DESC, a.name
                    """)
            }
        }
        #expect(rows.map(\.author) == ["Ada", "Bo", "Cy"])
        #expect(rows.map(\.notes) == [3, 2, 0])
        #expect(rows.map(\.scored) == [2, 2, 0])
        #expect(rows.map(\.total) == [9.0, 8.0, 0.0])  // total() is 0.0 for no rows
        #expect(rows.map(\.average) == [4.5, 4.0, nil])  // avg() is NULL
    }

    struct MonthlyRank: RowProjection, Equatable {
        var month: String, id: Int64, rank: Int64, runningCount: Int64
        init(_ row: SQLiteRow) throws(SQLiteError) {
            month = try row.text(0); id = try row.integer(1); rank = try row.integer(2); runningCount = try row.integer(3)
        }
    }

    @Test("A window over dates breaks ties by id")
    func windowOverDates() async throws {
        let rows = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in
                try tx.project(MonthlyRank.self, """
                    SELECT strftime('%Y-%m', created_on) AS month, id,
                           row_number() OVER (PARTITION BY strftime('%Y-%m', created_on) ORDER BY created_on, id),
                           count(*) OVER (ORDER BY created_on, id ROWS UNBOUNDED PRECEDING)
                    FROM notes ORDER BY created_on, id
                    """)
            }
        }
        #expect(rows.map(\.month) == ["2026-03", "2026-03", "2026-04", "2026-04", "2026-05"])
        #expect(rows.map(\.id) == [1, 2, 3, 4, 5])  // 3 and 4 share a date
        #expect(rows.map(\.rank) == [1, 2, 1, 2, 1])
        #expect(rows.map(\.runningCount) == [1, 2, 3, 4, 5])
    }

    @Test("Computed scalars and JSON projections keep SQL NULL, JSON null and a missing member apart")
    func scalarsAndJSON() async throws {
        let rows = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in
                try tx.query("""
                    SELECT id, length(title), upper(substr(title, 1, 1)), coalesce(score, -1.0),
                           meta ->> '$.tags[0]', json_array_length(meta, '$.tags'),
                           json_type(meta, '$.pinned'), meta -> '$.pinned'
                    FROM notes ORDER BY id
                    """)
            }
        }
        #expect(rows.count == 5)
        #expect(rows[0].values == [1, 11, "G", .real(4.5), "home", 2, "true", "true"])
        // pinned is JSON null: json_type says 'null', -> returns the JSON text 'null'.
        #expect(rows[1].values == [2, 11, "B", .real(-1.0), "bike", 1, "null", "null"])
        // pinned is missing: both are SQL NULL; an empty array has no first tag.
        #expect(rows[2].values == [3, 12, "G", .real(3.0), .null, 0, .null, .null])
        // meta itself is SQL NULL: every JSON function returns SQL NULL.
        #expect(rows[3].values == [4, 5, "T", .real(5.0), .null, .null, .null, .null])
    }

    struct SearchHit: RowProjection, Equatable {
        var id: Int64, title: String, rank: Double
        init(_ row: SQLiteRow) throws(SQLiteError) { id = try row.integer(0); title = try row.text(1); rank = try row.real(2) }
    }

    @Test("An FTS5 rank orders hits, ties by rowid, and zero hits map to an empty array")
    func ftsRank() async throws {
        let (hits, none) = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in
                let sql = """
                    SELECT n.id, n.title, bm25(notes_fts) AS rank
                    FROM notes_fts JOIN notes AS n ON n.id = notes_fts.rowid
                    WHERE notes_fts MATCH ? ORDER BY rank, n.id
                    """
                return (try tx.project(SearchHit.self, sql, ["garden"]), try tx.project(SearchHit.self, sql, ["zebra"]))
            }
        }
        #expect(Set(hits.map(\.id)) == [1, 3, 5])
        #expect(hits.map(\.rank) == hits.map(\.rank).sorted())
        #expect(hits.allSatisfy { $0.rank < 0 })  // bm25: smaller is better
        #expect(none.isEmpty)
    }

    @Test("Duplicate and missing aliases: names are a convenience, positions are the contract")
    func aliases() async throws {
        let row = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in
                try tx.queryOne("SELECT 1 AS x, 2 AS x, 3, n.title FROM notes AS n WHERE n.id = 1")
            }
        }
        let projection = try #require(row)
        #expect(projection.columnNames == ["x", "x", "3", "title"])  // unaliased: the expression text
        #expect(projection["x"] == 1)  // the first of the duplicates
        #expect(projection[1] == 2)
        #expect(projection["missing"] == nil)
        #expect(throws: SQLiteError.self) { try projection.integer(4) }
        do { _ = try projection.text(0) } catch { #expect(error.code == .typeMismatch) }
    }

    @Test("Raw rows keep NULL, empty values, normalization forms, NUL and Int64 extrema")
    func exactValues() async throws {
        let nfc = Array("é".utf8), nfd = Array("e\u{301}".utf8)
        let rows = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in
                try tx.queryRaw(
                    "SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?4 = ?5, typeof(?2), typeof(?3), CAST(?9 AS REAL) = CAST(?10 AS REAL)",
                    [.null, .text([]), .blob([]), .text(nfc), .text(nfd), .text([0x61, 0x00, 0x62]),
                     .integer(.min), .integer(.max), .integer(9_007_199_254_740_993), .integer(9_007_199_254_740_992)])
            }
        }
        let row = try #require(rows.first)
        #expect(row.values[0] == .null)
        #expect(row.values[1] == .text([]))
        #expect(row.values[2] == .blob([]))
        #expect(row.values[3] == .text(nfc) && row.values[4] == .text(nfd))
        #expect(row.values[5] == .text([0x61, 0x00, 0x62]))
        #expect(row.values[6] == .integer(.min) && row.values[7] == .integer(.max))
        #expect(row.values[8] == .integer(0))  // NFC and NFD are different text
        #expect(row.values[9] == .text(Array("text".utf8)) && row.values[10] == .text(Array("blob".utf8)))
        // Precision: two integers that differ are equal once converted to REAL.
        #expect(row.values[11] == .integer(1))
    }

    @Test("Integers stay exact; reading one as REAL is a visible, explicit conversion")
    func precision() async throws {
        let row = try await withCorpus { database in
            try await database.read { tx throws(SQLiteError) in try tx.queryOne("SELECT ?1, ?1 + 0.0", [.integer(9_007_199_254_740_993)]) }
        }
        let projection = try #require(row)
        #expect(try projection.integer(0) == 9_007_199_254_740_993)
        #expect(try projection.real(0) == 9_007_199_254_740_992)  // the accessor converts
        #expect(throws: SQLiteError.self) { try projection.integer(1) }  // REAL is not an integer
    }

    @Test("Row and byte limits fail the projection with typed errors")
    func limits() async throws {
        try await withCorpus { database in
            for (limits, code) in [(SQLiteQueryLimits(maxRows: 2), SQLiteError.Code.rowLimitExceeded),
                                   (SQLiteQueryLimits(maxBytes: 16), SQLiteError.Code.resultTooLarge)] {
                do {
                    _ = try await database.read { tx throws(SQLiteError) in
                        try tx.project(NoteByAuthor.self, """
                            SELECT n.id, n.title, a.name FROM notes AS n JOIN authors AS a ON a.id = n.author_id ORDER BY n.id
                            """, limits: limits)
                    }
                    Issue.record("no \(code)")
                } catch {
                    #expect((error as? SQLiteError)?.code == code)
                }
            }
        }
    }

    @Test("Projections in one read see one snapshot, and cancellation stops the next statement")
    func callerOwnedTransaction() async throws {
        try await withCorpus { database in
            let first = SQLiteTestLatch(), second = SQLiteTestLatch()
            let reading = Task {
                try await database.read { tx throws(SQLiteError) in
                    let before = try tx.scalar("SELECT count(*) FROM notes")
                    first.blockingWait()  // a write commits here
                    let after = try tx.scalar("SELECT count(*) FROM notes")
                    return (before, after)
                }
            }
            #expect(await first.waitUntilEntered())
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("INSERT INTO notes (id, author_id, title, body, created_on) VALUES (6, 3, 'New', 'x', '2026-06-01')")
            }
            first.open()
            let (before, after) = try await reading.value
            #expect(before == 5 && after == 5)  // one snapshot for the whole read

            let cancelled = Task {
                try await database.read { tx throws(SQLiteError) in
                    _ = try tx.scalar("SELECT count(*) FROM notes")
                    second.blockingWait()
                    return try tx.project(NoteByAuthor.self, "SELECT n.id, n.title, a.name FROM notes AS n JOIN authors AS a ON a.id = n.author_id")
                }
            }
            #expect(await second.waitUntilEntered())
            cancelled.cancel()
            second.open()
            guard case .failure(let error) = await cancelled.result else { Issue.record("cancelled read finished"); return }
            #expect(error as? SQLiteError == .interrupted)
        }
    }

    @Test("A projection is read-only: the reader refuses a write in the same statement")
    func readOnly() async throws {
        try await withCorpus { database in
            do {
                _ = try await database.read { tx throws(SQLiteError) in
                    try tx.query("UPDATE notes SET score = 0 RETURNING id")
                }
                Issue.record("a read wrote")
            } catch {
                let code = (error as? SQLiteError)?.code
                #expect(code == .readOnly || code == .notAuthorized)
            }
        }
    }
}
