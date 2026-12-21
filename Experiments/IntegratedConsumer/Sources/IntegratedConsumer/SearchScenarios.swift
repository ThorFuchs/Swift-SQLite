// SPDX-License-Identifier: Apache-2.0
import Foundation
import SQLiteSwift
import SQLiteSwiftVector

let embeddingColumn = SQLiteVectorColumn(table: "document_embeddings", column: "emb", dimension: 8, metric: .cosine)

/// A deterministic embedding per document. Documents 11 and 12 share one, to force a tie.
func embedding(for id: Int64) -> [Float] {
    var g = Generator(seed: UInt64(id == 12 ? 11 : id) &* 7919)
    return (0..<8).map { _ in Float(g.int(1..<1000)) / 100 }
}

func cosineDistance(_ a: [Float], _ b: [Float]) -> Double {
    var dot = 0.0, na = 0.0, nb = 0.0
    for i in a.indices { dot += Double(a[i]) * Double(b[i]); na += Double(a[i] * a[i]); nb += Double(b[i] * b[i]) }
    return 1 - dot / (na.squareRoot() * nb.squareRoot())
}

/// Lexical search with FTS5: every matching document, ranked by bm25 with the id as tie-breaker.
func lexicalSearch(_ checks: Checks, path: String) async throws {
    let seed = makeSeed()
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    try await database.write { (tx) throws(SQLiteError) in try loadSeed(seed, into: tx) }
    let query = "lantern"
    let read: @Sendable (SQLiteTransaction) throws(SQLiteError) -> [Int64] = { (tx) throws(SQLiteError) in
        try tx.query("""
            SELECT rowid FROM documents_fts WHERE documents_fts MATCH ? ORDER BY bm25(documents_fts), rowid
            """, [.text(query)]).map { (r) throws(SQLiteError) in try r.integer(0) }
    }
    let first = try await database.read(read)
    let expected = Set(seed.documents.filter { "\($0.title) \($0.summary)".split(separator: " ").contains(Substring(query)) }.map(\.id))
    try checks.expect(Set(first) == expected && first.count == expected.count, "FTS5 finds exactly the documents containing the term (\(expected.count))")
    try checks.expect(try await database.read(read) == first, "the ranking is stable across reads")
    // The derived index follows authoritative edits made through ordinary writes.
    try await database.write { (tx) throws(SQLiteError) in
        try tx.execute("INSERT INTO revisions VALUES (2, 'retitle')")
        try tx.execute("UPDATE documents SET title = 'lantern lantern', rev = 2 WHERE id = 1")
    }
    let after = try await database.read(read)
    try checks.expect(after.first == 1, "an edited document is searchable at once and ranks first")
    let check = await sqliteError {
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("INSERT INTO documents_fts(documents_fts, rank) VALUES ('integrity-check', 1)")
        }
    }
    try checks.expect(check == nil, "FTS5 integrity-check passes against the authoritative rows")
    await database.close()
}

/// Exact vector and hybrid search over embeddings that record their source revision.
/// Stale embeddings are excluded and counted, never ranked as current.
func vectorAndHybridSearch(_ checks: Checks, path: String) async throws {
    let seed = makeSeed()
    var configuration = SQLiteConfiguration(path: path)
    configuration.vectorColumns = [embeddingColumn]
    let database = try await SQLiteDatabase.open(configuration, migrations: consumerMigrations)
    try await database.write { (tx) throws(SQLiteError) in
        try loadSeed(seed, into: tx)
        for d in seed.documents {
            let e = try SQLiteEmbedding(embedding(for: d.id), for: embeddingColumn)
            try tx.execute("INSERT INTO document_embeddings VALUES (?, 1, ?)", [.integer(d.id), e.sqliteValue])
        }
        // Document 5 changes after it was embedded: its embedding is now stale.
        try tx.execute("INSERT INTO revisions VALUES (2, 'edit')")
        try tx.execute("UPDATE documents SET summary = summary || ' lantern', rev = 2 WHERE id = 5")
    }
    let probe = embedding(for: 5)  // the query is the stale document's own vector
    let queryValue = try SQLiteEmbedding(probe, for: embeddingColumn).sqliteValue

    let (ranked, stale, hybrid, lexical) = try await database.read { (tx) throws(SQLiteError) in
        (try tx.query("""
            SELECT d.id, v.distance FROM vector_full_scan('document_embeddings', 'emb', ?) AS v
            JOIN document_embeddings AS e ON e.doc_id = v.rowid
            JOIN documents AS d ON d.id = e.doc_id AND d.rev = e.source_rev
            ORDER BY v.distance, d.id LIMIT 15
            """, [queryValue]),
         try tx.scalar("""
            SELECT count(*) FROM document_embeddings AS e JOIN documents AS d ON d.id = e.doc_id WHERE d.rev <> e.source_rev
            """),
         try tx.query("""
            WITH lexical AS (
                SELECT rowid AS id, row_number() OVER (ORDER BY bm25(documents_fts), rowid) AS r
                FROM documents_fts WHERE documents_fts MATCH 'lantern'
            ), semantic AS (
                SELECT d.id, row_number() OVER (ORDER BY v.distance, d.id) AS r
                FROM vector_full_scan('document_embeddings', 'emb', ?) AS v
                JOIN document_embeddings AS e ON e.doc_id = v.rowid
                JOIN documents AS d ON d.id = e.doc_id AND d.rev = e.source_rev
            ), fused AS (
                SELECT id, sum(1.0 / (60 + r)) AS score FROM (SELECT * FROM lexical UNION ALL SELECT * FROM semantic) GROUP BY id
            )
            SELECT id, score FROM fused ORDER BY score DESC, id LIMIT 10
            """, [queryValue]),
         try tx.query("""
            SELECT rowid FROM documents_fts WHERE documents_fts MATCH 'lantern' ORDER BY bm25(documents_fts), rowid
            """))
    }
    let ids = try ranked.map { (r) throws(SQLiteError) in try r.integer(0) }
    try checks.expect(stale == .integer(1), "one stale embedding is counted")
    try checks.expect(!ids.contains(5), "the stale document is never ranked, not even for its own vector")

    // Swift reference: exact cosine distances over the eligible rows.
    let reference = seed.documents.filter { $0.id != 5 }
        .map { (id: $0.id, distance: cosineDistance(probe, embedding(for: $0.id))) }
        .sorted { ($0.distance, $0.id) < ($1.distance, $1.id) }
    let byID = Dictionary(uniqueKeysWithValues: reference.map { ($0.id, $0.distance) })
    let agrees = ids.indices.allSatisfy { abs(byID[ids[$0]]! - reference[$0].distance) < 1e-5 }
    try checks.expect(ids.count == 15 && agrees, "top-15 matches the Swift reference within float tolerance")
    // Ties: documents 11 and 12 have identical embeddings, so identical distances, ordered by id.
    let tieRows = try await database.read { (tx) throws(SQLiteError) in
        try tx.query("""
            SELECT v.rowid, v.distance FROM vector_full_scan('document_embeddings', 'emb', ?) AS v
            WHERE v.rowid IN (11, 12) ORDER BY v.distance, v.rowid
            """, [try SQLiteEmbedding(embedding(for: 11), for: embeddingColumn).sqliteValue])
    }
    try checks.expect(tieRows.map { $0[0] } == [.integer(11), .integer(12)] && tieRows[0][1] == tieRows[1][1],
                      "equal distances tie exactly and order by id")

    // Hybrid: recompute reciprocal rank fusion in Swift from the two ranked lists.
    let lexicalIDs = try lexical.map { (r) throws(SQLiteError) in try r.integer(0) }
    let allSemantic = try await database.read { (tx) throws(SQLiteError) in
        try tx.query("""
            SELECT d.id FROM vector_full_scan('document_embeddings', 'emb', ?) AS v
            JOIN document_embeddings AS e ON e.doc_id = v.rowid
            JOIN documents AS d ON d.id = e.doc_id AND d.rev = e.source_rev ORDER BY v.distance, d.id
            """, [queryValue]).map { (r) throws(SQLiteError) in try r.integer(0) }
    }
    var fused: [Int64: Double] = [:]
    for (i, id) in lexicalIDs.enumerated() { fused[id, default: 0] += 1.0 / Double(61 + i) }
    for (i, id) in allSemantic.enumerated() { fused[id, default: 0] += 1.0 / Double(61 + i) }
    let expectedHybrid = fused.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(10).map(\.key)
    let hybridIDs = try hybrid.map { (r) throws(SQLiteError) in try r.integer(0) }
    try checks.expect(hybridIDs == expectedHybrid, "hybrid ranking equals reciprocal rank fusion recomputed in Swift")
    try checks.expect(lexicalIDs.contains(5) && !allSemantic.contains(5),
                      "the edited document is found lexically from its current text, but not by its stale vector")

    // Validation happens before SQL: a zero vector for a cosine column is refused.
    let zero = await sqliteError { try SQLiteEmbedding([Float](repeating: 0, count: 8), for: embeddingColumn) }
    try checks.expect(zero?.code == .invalidArgument, "a zero embedding is refused for a cosine column")
    await database.close()
}

/// The negative consumer: without the SQLiteVector trait, vector search fails explicitly.
func optionalFeaturesUnavailable(_ checks: Checks, path: String) async throws {
    try checks.expect(!SQLiteVectorSearch.isAvailable && SQLiteVectorSearch.extensionVersion == nil,
                      "the default build reports vector search unavailable")
    var configuration = SQLiteConfiguration(path: path)
    configuration.vectorColumns = [embeddingColumn]
    let refused = await sqliteError { try await SQLiteDatabase.open(configuration, migrations: consumerMigrations) }
    try checks.expect(refused?.code == .invalidConfiguration, "declaring vector columns fails the open: \(String(describing: refused))")
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    let query = await sqliteError {
        try await database.read { (tx) throws(SQLiteError) in
            try tx.query("SELECT rowid FROM vector_full_scan('document_embeddings', 'emb', ?)", [.blob([UInt8](repeating: 0, count: 32))])
        }
    }
    try checks.expect(query != nil, "a vector query is an error, never an empty result")
    checks.note("vector query error: \(query.map { "\($0.code)" } ?? "none")")
    // Everything else in the profile still works: lexical search, JSONB, windows.
    let fts = try await database.read { (tx) throws(SQLiteError) in
        try tx.scalar("SELECT count(*) FROM documents_fts WHERE documents_fts MATCH 'lantern'")
    }
    try checks.expect(fts == .integer(0), "FTS5 is available without any trait")
    await database.close()
}
