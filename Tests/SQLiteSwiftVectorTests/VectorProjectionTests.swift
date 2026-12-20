// SPDX-License-Identifier: Apache-2.0

#if SQLiteVector
import SQLiteSwift
import SQLiteSwiftTesting
import SQLiteSwiftVector
import Testing

/// Q1 (#67): vector ranks as read-only projections, mapped by position, including a
/// hybrid ranking that fuses FTS5 and vector ranks in SQL.
@Suite("Vector rank projections", .timeLimit(.minutes(2)))
struct VectorProjectionTests {
    static let column = SQLiteVectorColumn(table: "notes", column: "emb", dimension: 8)
    static let words = ["garden", "bike", "taxes", "beans", "travel"]
    static let migrations = [
        SQLiteMigration(version: 1, name: "notes", sql: """
            CREATE TABLE notes (
                id INTEGER PRIMARY KEY, title TEXT NOT NULL,
                emb BLOB NOT NULL CHECK (typeof(emb) = 'blob' AND length(emb) = 32)
            );
            CREATE VIRTUAL TABLE notes_fts USING fts5(title, content='notes', content_rowid='id');
            """)
    ]

    struct Hit: Equatable {
        var id: Int64, title: String, score: Double
        init(_ row: SQLiteRow) throws(SQLiteError) { id = try row.integer(0); title = try row.text(1); score = try row.real(2) }
    }

    @Test("Vector and hybrid ranks map by position and match a Swift reference")
    func ranks() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteConfiguration(path: directory.file("notes.sqlite"))
        configuration.vectorColumns = [Self.column]
        let database = try await SQLiteDatabase.open(configuration, migrations: Self.migrations)
        var generator = SeededGenerator(state: 67)
        let notes = (1...60).map { id in
            (id: Int64(id), title: "\(Self.words[id % 5]) note \(id)", vector: generator.vector(8))
        }
        let rows = try notes.map { note throws(SQLiteError) in
            [SQLiteValue.integer(note.id), .text(note.title), try SQLiteEmbedding(note.vector, for: Self.column).sqliteValue]
        }
        try await database.write { tx throws(SQLiteError) in
            for row in rows { try tx.execute("INSERT INTO notes (id, title, emb) VALUES (?, ?, ?)", row) }
            try tx.execute("INSERT INTO notes_fts (rowid, title) SELECT id, title FROM notes")
        }
        let query = generator.vector(8)
        let bound = try SQLiteEmbedding(query, for: Self.column).sqliteValue

        let (vector, hybrid) = try await database.read { tx throws(SQLiteError) in
            let vector = try tx.query("""
                SELECT n.id, n.title, v.distance FROM vector_full_scan('notes', 'emb', ?1, 5) AS v
                JOIN notes AS n ON n.id = v.rowid ORDER BY v.distance, n.id
                """, [bound]).map { row throws(SQLiteError) in try Hit(row) }
            let hybrid = try tx.query("""
                WITH lex AS (SELECT rowid AS id, row_number() OVER (ORDER BY bm25(notes_fts), rowid) AS r
                             FROM notes_fts WHERE notes_fts MATCH ?2 ORDER BY bm25(notes_fts), rowid LIMIT 20),
                     vec AS (SELECT rowid AS id, row_number() OVER (ORDER BY distance, rowid) AS r
                             FROM vector_full_scan('notes', 'emb', ?1, 20)),
                     fused AS (SELECT id, sum(1.0 / (60 + r)) AS score
                               FROM (SELECT id, r FROM lex UNION ALL SELECT id, r FROM vec) GROUP BY id)
                SELECT n.id, n.title, f.score FROM fused AS f JOIN notes AS n ON n.id = f.id
                ORDER BY f.score DESC, n.id LIMIT 10
                """, [bound, "garden"]).map { row throws(SQLiteError) in try Hit(row) }
            return (vector, hybrid)
        }
        await database.close()

        let byDistance = notes.map { (id: $0.id, distance: cosineDistance(query, $0.vector)) }
            .sorted { ($0.distance, $0.id) < ($1.distance, $1.id) }
        #expect(vector.map(\.id) == byDistance.prefix(5).map(\.id))
        for (hit, reference) in zip(vector, byDistance) { #expect(abs(hit.score - reference.distance) < 1e-5) }

        // The same fusion in Swift. Every lexical hit has the same title shape, so
        // bm25 ties and the rowid decides the lexical order.
        let lexical = notes.filter { $0.title.hasPrefix("garden") }.map(\.id).sorted().prefix(20)
        var fused: [Int64: Double] = [:]
        for (rank, id) in lexical.enumerated() { fused[id, default: 0] += 1.0 / Double(61 + rank) }
        for (rank, entry) in byDistance.prefix(20).enumerated() { fused[entry.id, default: 0] += 1.0 / Double(61 + rank) }
        let expected = fused.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(10)
        #expect(hybrid.map(\.id) == expected.map(\.key))
        for (hit, entry) in zip(hybrid, expected) { #expect(abs(hit.score - entry.value) < 1e-12) }
    }
}
#endif
