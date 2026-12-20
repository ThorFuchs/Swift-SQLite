// SPDX-License-Identifier: Apache-2.0

#if SQLiteVector
import Foundation
import SQLiteSwift
import SQLiteSwiftTesting
import SQLiteSwiftVector
import Testing

/// Read-only sources (a file opened immutable, or an image in memory) never register
/// SQLite-Vector, whether or not the file carries its metadata: ordinary reads work,
/// vector functions are missing with a clear error, and the source is not changed.
@Suite("Vector search on read-only sources", .timeLimit(.minutes(2)))
struct VectorSourceTests {
    enum Kind: String, CaseIterable, Sendable { case file, image }

    /// A sealed copy of a vector database. `prepared`: its writer registered
    /// SQLite-Vector, so the copy carries `_sqliteai_vector`.
    func sealedCopy(_ directory: SQLiteTemporaryDirectory, prepared: Bool) async throws -> String {
        var configuration = SQLiteConfiguration(path: directory.file("live.sqlite"))
        if prepared { configuration.vectorColumns = [VectorSearchTests.column] }
        let database = try await SQLiteDatabase.open(configuration, migrations: VectorSearchTests.migrations)
        let embedding = try SQLiteEmbedding(
            Array(repeating: 0.5, count: VectorSearchTests.dimension), for: VectorSearchTests.column)
        try await database.write { tx throws(SQLiteError) in
            try tx.execute("INSERT INTO docs (id, tier, emb) VALUES (1, 'gold', ?)", [embedding.sqliteValue])
        }
        let sealed = directory.file("sealed.sqlite")
        try await database.vacuum(into: sealed)
        await database.close()
        return sealed
    }

    @Test("Reads work, vector search is unavailable, the source is unchanged",
          arguments: Kind.allCases, [false, true])
    func readOnlySource(kind: Kind, prepared: Bool) async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = try await sealedCopy(directory, prepared: prepared)
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let image = try SQLiteImage(bytes: before)
        let source = try await SQLiteSource.open(
            kind == .file ? SQLiteSourceConfiguration(path: path, mode: .immutable)
                          : SQLiteSourceConfiguration(image: image))

        let (count, metadata) = try await source.read { tx throws(SQLiteError) in
            (try tx.query("SELECT id FROM docs").count,
             try tx.query("SELECT name FROM sqlite_schema WHERE name = '_sqliteai_vector'").count)
        }
        #expect(count == 1)
        #expect(metadata == (prepared ? 1 : 0))

        for sql in ["SELECT vector_version()", "SELECT rowid FROM vector_full_scan('docs', 'emb', x'00', 1)"] {
            do {
                _ = try await source.read { tx throws(SQLiteError) in try tx.query(sql) }
                Issue.record("\(kind) source ran \(sql)")
            } catch {
                #expect(error.code == .sqlite)
                #expect(error.description.contains("no such function") || error.description.contains("no such table"))
            }
        }
        await source.close()

        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)
        #expect(image == (try SQLiteImage(bytes: before)))
    }
}
#endif
