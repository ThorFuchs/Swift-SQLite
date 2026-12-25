// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import SQLiteSwiftVector
import Testing

/// A small deterministic generator (SplitMix64), so every run sees the same vectors.
struct SeededGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) * 2 - 1 }
    mutating func vector(_ dimension: Int) -> [Float] { (0..<dimension).map { _ in unit() } }
}

func cosineDistance(_ a: [Float], _ b: [Float]) -> Double {
    var dot = 0.0, na = 0.0, nb = 0.0
    for i in a.indices {
        dot += Double(a[i]) * Double(b[i])
        na += Double(a[i]) * Double(a[i])
        nb += Double(b[i]) * Double(b[i])
    }
    return 1 - dot / (na.squareRoot() * nb.squareRoot())
}

@Suite("Vector columns")
struct VectorConfigurationTests {
    @Test("The configuration keeps the declared columns")
    func declaredColumns() throws {
        var configuration = SQLiteConfiguration(path: "/unused.sqlite")
        #expect(configuration.vectorColumns.isEmpty)
        let column = SQLiteVectorColumn(table: "docs", column: "emb", dimension: 8, metric: .dot)
        configuration.vectorColumns = [column]
        configuration.vectorColumns = [column]
        #expect(configuration.vectorColumns == [column])
        configuration.vectorColumns = []
        #expect(configuration.vectorColumns.isEmpty)
    }

    @Test("Reports whether SQLite-Vector is compiled in")
    func availability() {
        #if SQLiteVector
        #expect(SQLiteVectorSearch.isAvailable)
        #expect(SQLiteVectorSearch.extensionVersion == "1.2.0")
        #else
        #expect(!SQLiteVectorSearch.isAvailable)
        #expect(SQLiteVectorSearch.extensionVersion == nil)
        #endif
    }

    #if !SQLiteVector
    @Test("Without the trait, declaring vector columns fails the open")
    func missingTrait() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteConfiguration(path: directory.file("plain.sqlite"))
        configuration.vectorColumns = [SQLiteVectorColumn(table: "docs", column: "emb", dimension: 4)]
        do {
            let database = try await SQLiteDatabase.open(configuration, migrations: [])
            await database.close()
            Issue.record("open succeeded without SQLite-Vector")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }
    }
    #endif
}

#if SQLiteVector
@Suite("Vector search", .timeLimit(.minutes(2)))
struct VectorSearchTests {
    static let dimension = 16
    static let column = SQLiteVectorColumn(table: "docs", column: "emb", dimension: dimension)
    static let migrations = [
        SQLiteMigration(version: 1, name: "docs", sql: """
            CREATE TABLE docs (
                id INTEGER PRIMARY KEY,
                tier TEXT NOT NULL,
                emb BLOB NOT NULL CHECK (typeof(emb) = 'blob' AND length(emb) = \(4 * dimension))
            );
            """)
    ]

    func configuration(_ directory: SQLiteTemporaryDirectory, _ name: String = "vectors.sqlite") -> SQLiteConfiguration {
        var configuration = SQLiteConfiguration(path: directory.file(name))
        configuration.vectorColumns = [Self.column]
        return configuration
    }

    /// 400 documents, every fifth one "gold".
    func seed(_ database: SQLiteDatabase) async throws -> [(id: Int64, tier: String, vector: [Float])] {
        var generator = SeededGenerator(state: 66)
        let documents = (1...400).map { id in
            (id: Int64(id), tier: id % 5 == 0 ? "gold" : "plain", vector: generator.vector(Self.dimension))
        }
        let rows = try documents.map { document throws(SQLiteError) in
            [SQLiteValue.integer(document.id), .text(document.tier),
             try SQLiteEmbedding(document.vector, for: Self.column).sqliteValue]
        }
        try await database.write { tx throws(SQLiteError) in
            for row in rows { try tx.execute("INSERT INTO docs (id, tier, emb) VALUES (?, ?, ?)", row) }
        }
        return documents
    }

    @Test("Exact and filtered top-k match a reference on the writer and on readers")
    func topK() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(configuration(directory), migrations: Self.migrations)
        let documents = try await seed(database)
        var generator = SeededGenerator(state: 7)
        let k = 10
        for _ in 0..<5 {
            let query = generator.vector(Self.dimension)
            let bound = try SQLiteEmbedding(query, for: Self.column).sqliteValue
            func reference(_ candidates: [(id: Int64, tier: String, vector: [Float])]) -> [Int64] {
                candidates.map { (id: $0.id, distance: cosineDistance(query, $0.vector)) }
                    .sorted { ($0.distance, $0.id) < ($1.distance, $1.id) }
                    .prefix(k).map(\.id)
            }
            let exact = "SELECT rowid FROM vector_full_scan('docs', 'emb', ?, \(k)) ORDER BY distance, rowid"
            let filtered = """
                SELECT d.id FROM vector_full_scan('docs', 'emb', ?) AS v JOIN docs AS d ON d.id = v.rowid
                WHERE d.tier = 'gold' ORDER BY v.distance, d.id LIMIT \(k)
                """
            let onWriter = try await database.write { tx throws(SQLiteError) in
                try tx.query(exact, [bound]).map { row throws(SQLiteError) in try row.integer(0) }
            }
            let onReader = try await database.read { tx throws(SQLiteError) in
                try tx.query(exact, [bound]).map { row throws(SQLiteError) in try row.integer(0) }
            }
            let scoped = try await database.read { tx throws(SQLiteError) in
                try tx.query(filtered, [bound]).map { row throws(SQLiteError) in try row.integer(0) }
            }
            #expect(onWriter == reference(documents))
            #expect(onReader == reference(documents))
            #expect(scoped == reference(documents.filter { $0.tier == "gold" }))
        }
        await database.close()
    }

    @Test("Readers stay read-only and the metadata survives a reopen")
    func readersAndReopen() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var database = try await SQLiteDatabase.open(configuration(directory), migrations: Self.migrations)
        _ = try await seed(database)
        // Not even SQLite-Vector's own metadata can be written on a reader.
        do {
            _ = try await database.read { tx throws(SQLiteError) in
                try tx.query("DELETE FROM _sqliteai_vector")
            }
            Issue.record("a reader wrote metadata")
        } catch {
            #expect(error.code == .readOnly)
        }
        let tables = try await database.read { tx throws(SQLiteError) in
            try tx.query("SELECT name FROM sqlite_schema WHERE name = '_sqliteai_vector'").count
        }
        #expect(tables == 1)
        await database.close()

        database = try await SQLiteDatabase.open(configuration(directory), migrations: Self.migrations)
        let hits = try await database.read { tx throws(SQLiteError) in
            try tx.query("SELECT rowid FROM vector_full_scan('docs', 'emb', ?, 3)",
                         [try SQLiteEmbedding(Array(repeating: 1, count: Self.dimension), for: Self.column).sqliteValue]).count
        }
        #expect(hits == 3)
        await database.close()
    }

    @Test("The schema guard refuses values the embedding type would refuse")
    func schemaGuard() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(configuration(directory), migrations: Self.migrations)
        for value: SQLiteValue in [.null, .text("x"), .blob([0, 0, 0, 0])] {
            do {
                try await database.write { tx throws(SQLiteError) in
                    try tx.execute("INSERT INTO docs (tier, emb) VALUES ('plain', ?)", [value])
                }
                Issue.record("stored \(value)")
            } catch {
                #expect(error.code == .constraint)
            }
        }
        await database.close()
    }

    @Test("A declared column that the migrations do not create fails the open")
    func missingColumn() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteConfiguration(path: directory.file("missing.sqlite"))
        configuration.vectorColumns = [SQLiteVectorColumn(table: "nowhere", column: "emb", dimension: 4)]
        do {
            let database = try await SQLiteDatabase.open(configuration, migrations: [])
            await database.close()
            Issue.record("open succeeded")
        } catch {
            #expect(error.code == .sqlite)
            #expect(error.description.contains("nowhere"))
        }
    }

    @Test("An invalid declaration fails the open before anything is written")
    func invalidDeclaration() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteConfiguration(path: directory.file("invalid.sqlite"))
        configuration.vectorColumns = [SQLiteVectorColumn(table: "docs", column: "emb", dimension: 0)]
        do {
            let database = try await SQLiteDatabase.open(configuration, migrations: Self.migrations)
            await database.close()
            Issue.record("open succeeded")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }
    }
}
#endif
