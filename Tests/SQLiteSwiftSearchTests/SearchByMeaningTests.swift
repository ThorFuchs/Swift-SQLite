// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftSearch
import SQLiteSwiftTesting
import SQLiteSwiftVector
import Testing

@Suite("Searching by meaning")
struct SearchByMeaningTests {
    static let column = SQLiteVectorColumn(table: "notes", column: "emb", dimension: 2)

    @Test("An embedding needs a vector column of the index")
    func configuration() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("m.sqlite")), migrations: [])
        var index = SQLiteSearchIndex("notes_search", table: "notes", fields: ["title"])
        try await database.write { [index] tx throws(SQLiteError) in
            try tx.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT)")
            try tx.createSearchIndex(index)
        }
        let request = SQLiteSearchRequest("a", embedding: try SQLiteEmbedding([1, 0], dimension: 2))
        let withoutColumn = SQLiteSearcher(database, index: index)
        await #expect(throws: SQLiteError.self) { try await withoutColumn.search(request) }
        index.vectorColumn = SQLiteVectorColumn(table: "others", column: "emb", dimension: 2)
        let otherTable = SQLiteSearcher(database, index: index)
        await #expect(throws: SQLiteError.self) { try await otherTable.search("a") }
        await database.close()
    }

    #if SQLiteVector
    @Test("Meaning adds rows, lifts rows both lists agree on, and respects filter and distance")
    func meaning() async throws {
        let index = SQLiteSearchIndex("notes_search", table: "notes", fields: ["title"], vectorColumn: Self.column)
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteConfiguration(path: directory.file("v.sqlite"))
        configuration.vectorColumns = [Self.column]
        let database = try await SQLiteDatabase.open(configuration, migrations: [
            SQLiteMigration(version: 1, name: "notes") { tx throws(SQLiteError) in
                try tx.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL, distance INTEGER NOT NULL, emb BLOB NOT NULL)")
                try tx.createSearchIndex(index)
            }
        ])
        let rows: [(String, [Float])] = [("Auto", [0, 1]), ("Auto kaufen", [1, 0.1]), ("Fahrzeug", [1, 0]), ("Baum", [-1, 0])]
        try await database.write { tx throws(SQLiteError) in
            for (number, row) in rows.enumerated() {
                let embedding = try SQLiteEmbedding(row.1, for: Self.column)
                try tx.execute("INSERT INTO notes (title, distance, emb) VALUES (?, ?, ?)",
                               [.text(row.0), .integer(Int64(number)), embedding.sqliteValue])
            }
        }
        let searcher = SQLiteSearcher(database, index: index)
        #expect(try await searcher.search("auto").map(\.id) == [1, 2])

        var request = SQLiteSearchRequest("auto", embedding: try SQLiteEmbedding([1, 0], dimension: 2))
        request.maximumDistance = 0.5
        request.snippetLength = 5
        let hits = try await searcher.search(request)
        #expect(hits.map(\.id) == [2, 1, 3] || hits.map(\.id) == [2, 3, 1])
        #expect(hits.first { $0.id == 3 }?.match == .meaning)
        #expect(hits.first { $0.id == 2 }?.match == .word)
        #expect(hits.first { $0.id == 3 }?.snippet == nil)

        request.maximumDistance = nil
        #expect(try await searcher.search(request).count == 4)
        // The scan has a column "distance" too; the filter means the source table's.
        request.filter = .greaterThanOrEqual("distance", 2)
        request.limit = 1
        #expect(try await searcher.search(request).map(\.id) == [3])
        request.text = ""
        request.filter = nil
        #expect(try await searcher.search(request).map(\.id) == [3])
        request.embedding = try SQLiteEmbedding([1, 0, 0], dimension: 3)
        let wrongDimension = request
        await #expect(throws: SQLiteError.self) { try await searcher.search(wrongDimension) }
        await database.close()
    }
    #endif
}
