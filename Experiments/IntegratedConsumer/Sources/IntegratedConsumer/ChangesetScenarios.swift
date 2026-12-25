// SPDX-License-Identifier: Apache-2.0
import Foundation
import SQLiteSwift
import SQLiteSwiftChangesets

/// The authoritative tables the changeset carries. Search data isn't among them: the
/// replica's own triggers keep its full-text index up to date.
let capturedTables: [SQLiteIdentifier] = ["revisions", "people", "documents", "measurements", "kv_entries"]

/// One revision written to a store and carried to a second one as a logical changeset.
func logicalChangesets(_ checks: Checks, sourcePath: String, replicaPath: String) async throws {
    let seed = makeSeed()
    let source = try await SQLiteDatabase.open(SQLiteConfiguration(path: sourcePath), migrations: consumerMigrations)
    let replica = try await SQLiteDatabase.open(SQLiteConfiguration(path: replicaPath), migrations: consumerMigrations)
    for database in [source, replica] {
        try await database.write { (tx) throws(SQLiteError) in
            try loadSeed(seed, into: tx)
            try tx.executeRaw("INSERT INTO kv_entries VALUES (?, ?, '{\"v\":1}', 1)", [.blob(mapA), .blob([0x01])])
        }
    }
    @Sendable func state(_ database: SQLiteDatabase) async throws -> [String: Int64] {
        try await database.read { (tx) throws(SQLiteError) in try authoritativeDigest(tx) }
    }
    let start = try await state(source)
    try checks.expect(try await state(replica) == start, "both stores start equal")

    let captured = try await source.write { (tx) throws(SQLiteError) in
        try tx.capturingChanges(to: capturedTables) { () throws(SQLiteError) in
            try tx.execute("INSERT INTO revisions VALUES (2, 'edit')")
            try tx.execute("INSERT INTO people VALUES (13, 'Person 13', 2)")
            try tx.execute("INSERT INTO documents (id, owner, rev, title, summary, body) VALUES (121, 13, 2, 'new beacon', 'beacon', jsonb(?))",
                           [.text(documentBody(status: "draft", score: 1, owner: 13))])
            try tx.execute("UPDATE documents SET body = jsonb_set(body, '$.status', 'published'), summary = 'beacon', rev = 2 WHERE id = 5")
            try tx.execute("DELETE FROM documents WHERE id = 7")
            try tx.execute("UPDATE measurements SET steps = steps + 1 WHERE person = 3")
            try tx.executeRaw("INSERT INTO kv_entries VALUES (?, ?, 'null', 2)", [.blob(mapA), .blob([0x02])])
            try tx.executeRaw("DELETE FROM kv_entries WHERE key = ?", [.blob([0x01])])
        }.changeset
    }
    let target = try await state(source)
    try checks.expect(target != start, "the write changed the source")

    // Any transport works: the changeset is a Codable value.
    let message = try JSONEncoder().encode(captured)
    let received = try JSONDecoder().decode(SQLiteChangeset.self, from: message)
    let result = try await replica.write { (tx) throws(SQLiteError) in try tx.apply(received) }
    try checks.expect(result == SQLiteChangesetResult(), "every change fits the replica without a conflict")
    try checks.expect(try await state(replica) == target, "every authoritative table equals the source")
    let found = try await replica.write { (tx) throws(SQLiteError) in
        try tx.execute("INSERT INTO documents_fts(documents_fts, rank) VALUES ('integrity-check', 1)")
        return try tx.query("SELECT rowid FROM documents_fts WHERE documents_fts MATCH 'beacon' ORDER BY rowid")
            .map { (row) throws(SQLiteError) in try row.integer(0) }
    }
    try checks.expect(found == [5, 121], "the replica's full-text index followed")

    let repeated = await sqliteError {
        try await replica.write { (tx) throws(SQLiteError) in try tx.apply(received) }
    }
    try checks.expect(repeated?.code == .changesetConflict, "applying it twice is a conflict, not a silent merge")
    try checks.expect(try await state(replica) == target, "the refused changeset left nothing behind")
    await source.close()
    await replica.close()
    checks.note("\(captured.bytes.count) bytes for one revision across \(capturedTables.count) tables.")
}

/// Without the trait the same call fails, and the write around it rolls back.
func changesetsUnavailable(_ checks: Checks, path: String) async throws {
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    let refused = await sqliteError {
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("INSERT INTO revisions VALUES (1, 'seed')")
            _ = try tx.capturingChanges(to: capturedTables) { () throws(SQLiteError) in }
        }
    }
    try checks.expect(refused?.code == .invalidConfiguration, "capturing fails explicitly: \(String(describing: refused))")
    let revisions = try await database.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM revisions") }
    try checks.expect(revisions == .integer(0), "the write around it rolled back")
    await database.close()
}
