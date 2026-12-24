// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// D1 (#65): JSON documents as fields of related records, in one relational
/// transaction, with SQLite's native JSON functions only (no SwiftJSON). The corpus
/// and its authority rules are in `DocumentCorpus`.
@Suite("D1 documents in the relational model", .timeLimit(.minutes(2)))
struct DocumentWorkloadTests {
    /// Opens the seeded corpus in a fresh directory.
    private func withCorpus<T>(
        _ body: (SQLiteDatabase, SQLiteTemporaryDirectory) async throws -> T
    ) async throws -> T {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("documents.sqlite")), migrations: DocumentCorpus.migrations)
        do {
            try await database.write { (tx) throws(SQLiteError) in try DocumentCorpus.seed(tx) }
            let result = try await body(database, directory)
            await database.close()
            return result
        } catch {
            await database.close()
            throw error
        }
    }

    /// The query plan's detail lines, joined; checked only for an index name.
    private static func plan(_ tx: SQLiteTransaction, _ sql: String, _ bindings: [SQLiteValue]) throws(SQLiteError) -> String {
        var lines: [String] = []
        for row in try tx.query("EXPLAIN QUERY PLAN " + sql, bindings) { lines.append(try row.text(3)) }
        return lines.joined(separator: "\n")
    }

    private func ids(_ rows: [SQLiteRow]) throws -> [String] { try rows.map { try $0.text(0) } }

    // MARK: CRUD, joins, indexes

    @Test("Create, look up by stable ID, join authors and derived tags, filter by an indexed field")
    func createLookupJoin() async throws {
        try await withCorpus { database, _ in
            let (title, byAuthor, byTag, open) = try await database.read { (tx) throws(SQLiteError) in
                (try tx.scalar("SELECT body ->> '$.title' FROM documents WHERE id = ?", ["doc-b"]),
                 try tx.query("""
                    SELECT d.id FROM documents d JOIN authors a ON a.id = d.author_id
                    WHERE a.handle = ? ORDER BY d.id
                    """, ["ada"]),
                 try tx.query("""
                    SELECT d.id FROM document_tags g JOIN documents d ON d.id = g.document_id
                    WHERE g.tag = ? ORDER BY d.id
                    """, ["sqlite"]),
                 try tx.query("SELECT id FROM documents WHERE status = ? ORDER BY id", ["open"]))
            }
            #expect(title == .text("Joins"))
            #expect(try ids(byAuthor) == ["doc-a", "doc-b"])
            #expect(try ids(byTag) == ["doc-a", "doc-b"])
            #expect(try ids(open) == ["doc-a", "doc-c"])
        }
    }

    @Test("The status filter uses its index; the plan is checked by index name only")
    func indexUsage() async throws {
        try await withCorpus { database, _ in
            let plan = try await database.read { (tx) throws(SQLiteError) -> String in
                try Self.plan(tx, "SELECT id FROM documents WHERE status = ?", ["open"])
            }
            #expect(plan.contains("documents_status"), "plan: \(plan)")
        }
    }

    @Test("Array traversal: json_each over a document field, and a count per tag")
    func arrayTraversal() async throws {
        try await withCorpus { database, _ in
            let rows = try await database.read { (tx) throws(SQLiteError) in
                try tx.query("""
                    SELECT t.value, count(*) FROM documents d, json_each(d.body, '$.tags') t
                    GROUP BY t.value ORDER BY count(*) DESC, t.value
                    """)
            }
            #expect(rows.map(\.values) == [
                [.text("sqlite"), .integer(2)], [.text("json"), .integer(1)], [.text("swift"), .integer(1)],
            ])
        }
    }

    @Test("Conditional update with a version check; a stale version changes nothing")
    func conditionalUpdate() async throws {
        try await withCorpus { database, _ in
            let json = #"{"title":"Indexes","status":"done","tags":["sqlite","index"],"words":130}"#
            let (first, stale) = try await database.write { (tx) throws(SQLiteError) in
                (try DocumentCorpus.replace(tx, id: "doc-a", expectedVersion: 1, json: json),
                 try DocumentCorpus.replace(tx, id: "doc-a", expectedVersion: 1, json: "{}"))
            }
            #expect(first && !stale)
            let (row, tags, drift) = try await database.read { (tx) throws(SQLiteError) in
                (try tx.queryOne("SELECT version, status, json(body) FROM documents WHERE id = 'doc-a'"),
                 try tx.query("SELECT tag FROM document_tags WHERE document_id = 'doc-a' ORDER BY tag"),
                 try tx.query(DocumentCorpus.tagDrift))
            }
            #expect(row?.values == [.integer(2), .text("done"), .text(json)])
            #expect(try ids(tags) == ["index", "sqlite"])
            #expect(drift.isEmpty)
        }
    }

    @Test("Partial path updates with json_set and json_remove; derived columns follow")
    func partialUpdate() async throws {
        try await withCorpus { database, _ in
            let row = try await database.write { (tx) throws(SQLiteError) in
                let changes = try tx.execute("""
                    UPDATE documents
                    SET body = jsonb_remove(jsonb_set(body, '$.status', ?, '$.owner.name', ?), '$.words'),
                        version = version + 1
                    WHERE id = ? AND version = ?
                    """, ["done", "Ada", "doc-c", .integer(1)])
                guard changes.changedRows == 1 else { throw .misuse("expected one row") }
                return try tx.queryOne("SELECT status, body ->> '$.owner.name', json_type(body, '$.words'), version FROM documents WHERE id = 'doc-c'")
            }
            #expect(row?.values == [.text("done"), .text("Ada"), .null, .integer(2)])
        }
    }

    @Test("Deletes: an author with documents is refused; a document's tags cascade")
    func deletes() async throws {
        try await withCorpus { database, _ in
            let refused = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.execute("DELETE FROM authors WHERE handle = ?", ["ada"])
                }
            }
            #expect(refused?.code == .constraint)
            let remaining = try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("DELETE FROM documents WHERE id = ?", ["doc-a"])
                return try tx.scalar("SELECT count(*) FROM document_tags WHERE document_id = 'doc-a'")
            }
            #expect(remaining == .integer(0))
        }
    }

    // MARK: Absence and kinds

    @Test("Absent record, SQL NULL, absent member, JSON null and wrong kind stay distinct")
    func absenceAndKinds() async throws {
        try await withCorpus { database, _ in
            let (absent, sqlNull, member, jsonNull, kind, arrow) = try await database.read { (tx) throws(SQLiteError) in
                (try tx.queryOne("SELECT body FROM documents WHERE id = ?", ["doc-missing"]),
                 try tx.scalar("SELECT jsonb(?)", [.null]),
                 try tx.scalar("SELECT json_type(body, '$.review') FROM documents WHERE id = 'doc-a'"),
                 try tx.scalar("SELECT json_type(body, '$.review') FROM documents WHERE id = 'doc-c'"),
                 try tx.scalar("SELECT json_type(body, '$.title') FROM documents WHERE id = 'doc-c'"),
                 try tx.query("SELECT id, body -> '$.review', body ->> '$.review' FROM documents ORDER BY id"))
            }
            #expect(absent == nil)                    // no row at all
            #expect(sqlNull == .null)                 // SQL NULL in, SQL NULL out
            #expect(member == .null)                  // absent member: json_type is SQL NULL
            #expect(jsonNull == .text("null"))        // JSON null: json_type says 'null'
            #expect(kind == .text("text"))            // wrong kind is visible, not coerced
            // `->>` folds both absences into SQL NULL; `->` keeps JSON null as 'null'.
            #expect(arrow.map(\.values) == [
                [.text("doc-a"), .null, .null], [.text("doc-b"), .null, .null], [.text("doc-c"), .text("null"), .null],
            ])
        }
    }

    // MARK: Admission and precision

    @Test("Admission: strict RFC 8259 only; JSON5, malformed text and BLOBs are refused")
    func admission() async throws {
        try await withCorpus { database, _ in
            let json5 = "{title:'Loose',status:'open',}"
            let refusals = try await database.write { (tx) throws(SQLiteError) -> [SQLiteError.Code?] in
                func attempt(_ id: String, _ json: String) -> SQLiteError.Code? {
                    do throws(SQLiteError) {
                        try DocumentCorpus.insert(tx, id: id, author: 3, json: json)
                        return nil
                    } catch { return error.code }
                }
                return [attempt("j5", json5), attempt("bad", "{"), attempt("ctl", "{\"t\":\"a\u{01}b\"}")]
            }
            #expect(refusals == [.invalidArgument, .invalidArgument, .invalidArgument])
            let (loose, blob, escaped) = try await database.read { (tx) throws(SQLiteError) in
                // jsonb() on its own accepts JSON5 and normalizes it: the guard matters.
                (try tx.scalar("SELECT json(jsonb(?))", [.text(json5)]),
                 // The column's CHECK refuses a BLOB that is not well-formed JSONB.
                 try tx.scalar("SELECT json_valid(?, 8)", [.blob([0x00, 0x01])]),
                 try tx.scalar(#"SELECT json_valid(?, 1) AND (? ->> '$.t') = ?"#,
                               [.text(#"{"t":"a\u0001b"}"#), .text(#"{"t":"a\u0001b"}"#), .text("a\u{01}b")]))
            }
            #expect(loose == .text(#"{"title":"Loose","status":"open"}"#))
            #expect(blob == .integer(0))
            #expect(escaped == .integer(1))
            let forced = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.execute("INSERT INTO documents (id, version, author_id, body) VALUES ('raw', 1, 3, ?)",
                                   [.blob([0x00, 0x01])])
                }
            }
            // Refused before the CHECK runs: the generated status column already fails
            // to read the malformed BLOB. Either way, nothing is stored.
            #expect(forced?.code == .constraint || forced?.description.contains("malformed JSON") == true,
                    "\(String(describing: forced))")
        }
    }

    @Test("Keys are compared by bytes: NFC and NFD spell different members; quoted paths escape dots")
    func keysAndPaths() async throws {
        let nfc = "caf\u{E9}", nfd = "cafe\u{301}"
        let doc = "{\"\(nfc)\":1,\"a.b\":2,\"a\":{\"b\":3},\"with space\":4}"
        let row = try await withCorpus { database, _ in
            try await database.read { (tx) throws(SQLiteError) in
                try tx.queryOne("""
                    SELECT ?1 ->> ?2, ?1 ->> ?3, ?1 ->> '$."a.b"', ?1 ->> '$.a.b', ?1 ->> '$."with space"'
                    """, [.text(doc), .text("$.\"\(nfc)\""), .text("$.\"\(nfd)\"")])
            }
        }
        #expect(row?.values == [.integer(1), .null, .integer(2), .integer(3), .integer(4)])
    }

    @Test("Whole documents keep number text and duplicates; scalar extraction is narrower")
    func precisionAndDuplicates() async throws {
        let doc = #"{"big":18446744073709551616,"exact":9007199254740993,"dec":0.1,"exp":1.5e3,"dup":1,"dup":2}"#
        let row = try await withCorpus { database, _ in
            try await database.read { (tx) throws(SQLiteError) in
                try tx.queryOne("""
                    SELECT json_valid(?1, 1), json(jsonb(?1)) = ?1,
                           ?1 ->> '$.exact', typeof(?1 ->> '$.big'), ?1 ->> '$.dec', ?1 ->> '$.exp',
                           ?1 ->> '$.dup'
                    """, [.text(doc)])
            }
        }
        let values = try #require(row?.values)
        #expect(values[0] == .integer(1))                     // duplicates are valid RFC 8259 text here
        #expect(values[1] == .integer(1))                     // the JSONB round trip keeps the text
        #expect(values[2] == .integer(9_007_199_254_740_993)) // exact above 2^53
        #expect(values[3] == .text("real"))                   // beyond Int64: extraction becomes a REAL
        #expect(values[4] == .real(0.1))
        #expect(values[5] == .real(1500))
        #expect(values[6] == .integer(1) || values[6] == .integer(2)) // which duplicate wins is not a contract
    }

    // MARK: Search and projections

    @Test("Full-text search and a ranked projection read the same corpus; a rebuild follows the bodies")
    func searchAndProjection() async throws {
        try await withCorpus { database, _ in
            let rebuild = """
                INSERT INTO document_search (id, title, tags)
                SELECT d.id, d.body ->> '$.title',
                       (SELECT group_concat(tag, ' ') FROM document_tags g WHERE g.document_id = d.id)
                FROM documents d
                """
            let search = "SELECT id FROM document_search WHERE document_search MATCH ? ORDER BY id"
            let (before, after) = try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("CREATE VIRTUAL TABLE document_search USING fts5(id UNINDEXED, title, tags)")
                try tx.execute(rebuild)
                let before = try tx.query(search, ["sqlite"])
                _ = try DocumentCorpus.replace(
                    tx, id: "doc-b", expectedVersion: 1, json: #"{"title":"Joins","status":"done","tags":["sql"],"words":80}"#)
                try tx.execute("DELETE FROM document_search")
                try tx.execute(rebuild)
                return (before, try tx.query(search, ["sqlite"]))
            }
            #expect(try ids(before) == ["doc-a", "doc-b"])
            #expect(try ids(after) == ["doc-a"])

            let longest = try await database.read { (tx) throws(SQLiteError) in
                try tx.query("""
                    SELECT a.handle, d.id, row_number() OVER (PARTITION BY a.id ORDER BY d.body ->> '$.words' DESC) AS place
                    FROM documents d JOIN authors a ON a.id = d.author_id ORDER BY a.handle, place
                    """)
            }
            #expect(longest.map(\.values) == [
                [.text("ada"), .text("doc-a"), .integer(1)], [.text("ada"), .text("doc-b"), .integer(2)],
                [.text("bob"), .text("doc-c"), .integer(1)],
            ])
        }
    }

    // MARK: Transactions, migration, reopen

    @Test("A failed multi-record write leaves no partial change, also after reopen")
    func failedWriteAfterReopen() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("documents.sqlite")
        var database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: DocumentCorpus.migrations)
        try await database.write { (tx) throws(SQLiteError) in try DocumentCorpus.seed(tx) }
        let failure = await caught {
            try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("INSERT INTO authors (id, handle) VALUES (4, 'dee')")
                try DocumentCorpus.insert(tx, id: "doc-d", author: 4, json: #"{"title":"New","status":"open","tags":["x"]}"#)
                _ = try DocumentCorpus.replace(tx, id: "doc-a", expectedVersion: 1, json: #"{"status":"gone"}"#)
                try DocumentCorpus.insert(tx, id: "doc-e", author: 99, json: #"{"status":"open"}"#) // no author 99
            }
        }
        #expect(failure?.code == .constraint)
        await database.close()
        database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: DocumentCorpus.migrations)
        let state = try await database.read { (tx) throws(SQLiteError) in
            (try tx.scalar("SELECT count(*) FROM authors"),
             try tx.query("SELECT id, version, status FROM documents ORDER BY id"),
             try tx.scalar("SELECT count(*) FROM document_tags"),
             try tx.query(DocumentCorpus.tagDrift))
        }
        await database.close()
        #expect(state.0 == .integer(3))
        #expect(state.1.map(\.values) == [
            [.text("doc-a"), .integer(1), .text("open")], [.text("doc-b"), .integer(1), .text("done")],
            [.text("doc-c"), .integer(1), .text("open")],
        ])
        #expect(state.2 == .integer(4))
        #expect(state.3.isEmpty)
    }

    @Test("Rollback by decision keeps the corpus unchanged")
    func rollbackByDecision() async throws {
        try await withCorpus { database, _ in
            let conflict = try await database.writeOrRollback { (tx) throws(SQLiteError) -> SQLiteTransactionOutcome<Bool> in
                try tx.execute("DELETE FROM documents WHERE id = 'doc-b'")
                let stale = try DocumentCorpus.replace(tx, id: "doc-a", expectedVersion: 7, json: "{}")
                return stale ? .commit(false) : .rollback(true)
            }
            #expect(conflict)
            let count = try await database.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM documents") }
            #expect(count == .integer(3))
        }
    }

    @Test("A migration adds a derived, indexed field to existing documents without rewriting them")
    func migrationAddsDerivedField() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("documents.sqlite")
        let v1 = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: DocumentCorpus.migrations)
        try await v1.write { (tx) throws(SQLiteError) in try DocumentCorpus.seed(tx) }
        await v1.close()
        let v2 = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: DocumentCorpus.migrationsV2)
        let (version, titles, plan) = try await v2.read { (tx) throws(SQLiteError) in
            (try tx.userVersion(),
             try tx.query("SELECT id, title, version FROM documents WHERE title >= ? ORDER BY title", ["B"]),
             try Self.plan(tx, "SELECT id FROM documents WHERE title = ?", ["Joins"]))
        }
        await v2.close()
        #expect(version == 2)
        #expect(titles.map(\.values) == [[.text("doc-a"), .text("Indexes"), .integer(1)],
                                         [.text("doc-b"), .text("Joins"), .integer(1)]])
        #expect(plan.contains("documents_title"), "plan: \(plan)")
    }
}
