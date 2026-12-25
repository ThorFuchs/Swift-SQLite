// SPDX-License-Identifier: Apache-2.0

#if SQLiteVector
import SQLiteSwift
import SQLiteSwiftTesting
import SQLiteSwiftVector
import Testing

/// Search data that is derived from documents (#66): the FTS5 index can be rebuilt, and
/// embeddings of another model or an older text never rank against the current ones.
@Suite("Derived search state", .timeLimit(.minutes(2)))
struct DerivedStateTests {
    static let column = SQLiteVectorColumn(table: "embeddings", column: "emb", dimension: 4)
    static let migrations = [
        SQLiteMigration(version: 1, name: "documents", sql: """
            CREATE TABLE documents (id INTEGER PRIMARY KEY, body TEXT NOT NULL, revision INTEGER NOT NULL);
            CREATE TABLE embeddings (
                id INTEGER PRIMARY KEY, document INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                model TEXT NOT NULL, revision INTEGER NOT NULL,
                emb BLOB NOT NULL CHECK (typeof(emb) = 'blob' AND length(emb) = 16),
                UNIQUE (document, model));
            CREATE VIRTUAL TABLE documents_fts USING fts5(body, content='documents', content_rowid='id');
            """)
    ]

    func open(_ directory: SQLiteTemporaryDirectory) async throws -> SQLiteDatabase {
        var configuration = SQLiteConfiguration(path: directory.file("derived.sqlite"))
        configuration.vectorColumns = [Self.column]
        let database = try await SQLiteDatabase.open(configuration, migrations: Self.migrations)
        try await database.write { tx throws(SQLiteError) in
            for (id, body) in [(1, "red lantern"), (2, "blue bicycle"), (3, "red bicycle")] {
                try tx.execute("INSERT INTO documents VALUES (?, ?, 1)", [.integer(Int64(id)), .text(body)])
            }
        }
        return database
    }

    @Test("Rebuilding the FTS5 index brings it back in line with the documents")
    func rebuildFullText() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        @Sendable func matches(_ tx: SQLiteTransaction) throws(SQLiteError) -> [Int64] {
            try tx.query("SELECT rowid FROM documents_fts WHERE documents_fts MATCH 'red' ORDER BY rowid")
                .map { row throws(SQLiteError) in try row.integer(0) }
        }
        // The documents were written without index triggers, so the index is behind.
        let behind = try await database.read { tx throws(SQLiteError) in try matches(tx) }
        #expect(behind.isEmpty)
        let mismatch = await #expect(throws: SQLiteError.self) {
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("INSERT INTO documents_fts(documents_fts, rank) VALUES ('integrity-check', 1)")
            }
        }
        #expect(mismatch?.code == .corrupt)
        try await database.write { tx throws(SQLiteError) in
            try tx.execute("INSERT INTO documents_fts(documents_fts) VALUES ('rebuild')")
            try tx.execute("INSERT INTO documents_fts(documents_fts, rank) VALUES ('integrity-check', 1)")
        }
        let rebuilt = try await database.read { tx throws(SQLiteError) in try matches(tx) }
        #expect(rebuilt == [1, 3])
        await database.close()
    }

    @Test("Embeddings of another model or an older revision never rank, however close they are")
    func modelsAndRevisions() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        let probe: [Float] = [1, 0, 0, 0]
        let ranked = try await database.write { tx throws(SQLiteError) in
            func add(_ document: Int64, _ model: String, _ revision: Int64, _ vector: [Float]) throws(SQLiteError) {
                try tx.execute("INSERT INTO embeddings (document, model, revision, emb) VALUES (?, ?, ?, ?)",
                               [.integer(document), .text(model), .integer(revision),
                                try SQLiteEmbedding(vector, for: Self.column).sqliteValue])
            }
            try add(1, "current", 1, [0.5, 1, 0, 0])
            try add(2, "current", 1, probe)  // becomes stale below
            try add(3, "current", 1, [1, 1, 0, 0])
            try add(3, "older", 1, probe)    // same document, other model
            try tx.execute("UPDATE documents SET body = 'green bicycle', revision = 2 WHERE id = 2")
            return try tx.query("""
                SELECT d.id FROM vector_full_scan('embeddings', 'emb', ?) AS v
                CROSS JOIN embeddings AS e ON e.id = v.rowid
                JOIN documents AS d ON d.id = e.document AND d.revision = e.revision
                WHERE e.model = ? ORDER BY v.distance, d.id
                """, [try SQLiteEmbedding(probe, for: Self.column).sqliteValue, .text("current")])
                .map { row throws(SQLiteError) in try row.integer(0) }
        }
        #expect(ranked == [3, 1])
        #expect(throws: SQLiteError.self) { try SQLiteEmbedding([1, 0, 0], for: Self.column) }
        await database.close()
    }
}
#endif
