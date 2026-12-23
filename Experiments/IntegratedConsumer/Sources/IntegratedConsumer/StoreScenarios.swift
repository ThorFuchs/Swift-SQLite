// SPDX-License-Identifier: Apache-2.0
import Foundation
import SQLiteSwift
import SQLiteSwiftModels

/// The scoped exact-key mapping: two maps share the table and never see each other's keys.
let mapA: [UInt8] = Array(repeating: 0xA1, count: 16)
let mapB: [UInt8] = Array(repeating: 0xB2, count: 16)

/// Records, validated documents and a scoped exact-key mapping committed as one
/// revision; a failing write rolls every participating row back, before and after reopen.
func coherentRevision(_ checks: Checks, path: String) async throws {
    let seed = makeSeed()
    var database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    try await database.write { (tx) throws(SQLiteError) in try loadSeed(seed, into: tx) }

    // Revision 2 touches every kind of authoritative row in one transaction.
    func revision(_ rev: Int64, failAtEnd: Bool) -> @Sendable (SQLiteTransaction) throws(SQLiteError) -> Void {
        { (tx) throws(SQLiteError) in
            try tx.execute("INSERT INTO revisions VALUES (?, ?)", [.integer(rev), .text("revision \(rev)")])
            try tx.execute("UPDATE people SET name = name || '*', rev = ? WHERE id = 1", [.integer(rev)])
            try tx.execute("""
                UPDATE documents SET rev = ?, body = jsonb_set(body, '$.status', 'published') WHERE id = 7
                """, [.integer(rev)])
            try tx.executeRaw("INSERT INTO kv_entries VALUES (?, ?, ?, ?)",
                              [.blob(mapA), .blob([0x00, UInt8(rev)]), .text(Array(#"{"v":\#(rev)}"#.utf8)), .integer(rev)])
            try tx.executeRaw("INSERT INTO kv_entries VALUES (?, ?, ?, ?)",
                              [.blob(mapB), .blob([0x00, UInt8(rev)]), .text(Array(#"{"v":-\#(rev)}"#.utf8)), .integer(rev)])
            if failAtEnd {  // a document whose owner doesn't exist: the foreign key refuses it
                try tx.execute("INSERT INTO documents (id, owner, rev, title, summary, body) VALUES (999, 404, ?, 'x', 'x', jsonb('{}'))",
                               [.integer(rev)])
            }
        }
    }
    try await database.write(revision(2, failAtEnd: false))
    let committed = try await database.read { (tx) throws(SQLiteError) in try authoritativeDigest(tx) }

    for round in ["open", "reopened"] {
        let failed = await sqliteError { try await database.write(revision(3, failAtEnd: true)) }
        try checks.expect(failed?.code == .constraint, "\(round): failing write throws constraint, got \(String(describing: failed))")
        let after = try await database.read { (tx) throws(SQLiteError) in try authoritativeDigest(tx) }
        try checks.expect(after == committed, "\(round): a failed revision leaves every authoritative table unchanged")
        let state = try await database.read { (tx) throws(SQLiteError) in
            (try tx.scalar("SELECT max(rev) FROM revisions"),
             try tx.scalar("SELECT status FROM documents WHERE id = 7"),
             try tx.queryRaw("SELECT key, payload FROM kv_entries WHERE map_id = ? ORDER BY key", [.blob(mapA)]),
             try tx.scalar("SELECT count(*) FROM kv_entries WHERE map_id = ? AND key = ?", [.blob(mapB), .blob([0x00, 0x02])]))
        }
        try checks.expect(state.0 == .integer(2), "\(round): the revision stays 2")
        try checks.expect(state.1 == .text("published"), "\(round): the document filter column follows the JSONB body")
        try checks.expect(state.2.map(\.values) == [[.blob([0x00, 0x02]), .text(Array(#"{"v":2}"#.utf8))]],
                          "\(round): map A holds exactly its own key")
        try checks.expect(state.3 == .integer(1), "\(round): map B's equal key is a separate entry")
        if round == "open" {
            await database.close()
            database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
            let reopened = try await database.read { (tx) throws(SQLiteError) in try authoritativeDigest(tx) }
            try checks.expect(reopened == committed, "reopen: the committed revision is intact")
        }
    }

    // Validation refuses invalid documents and key-value payloads in SQL.
    let badDocument = await sqliteError {
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("INSERT INTO documents (id, owner, rev, title, summary, body) VALUES (500, 1, 2, 'x', 'x', ?)",
                           [.blob([0x01, 0x02, 0x03])])
        }
    }
    try checks.expect(badDocument != nil, "a body that isn't JSONB is refused")
    checks.note("Invalid JSONB is refused with \(badDocument.map { "\($0)" } ?? "-").")
    let badPayload = await sqliteError {
        try await database.write { (tx) throws(SQLiteError) in
            try tx.executeRaw("INSERT INTO kv_entries VALUES (?, ?, ?, 2)", [.blob(mapA), .blob([0x09]), .text(Array("{".utf8))])
        }
    }
    try checks.expect(badPayload?.code == .constraint, "a key-value payload that isn't JSON is refused")
    try checks.expect(try await database.integrityCheck().isIntact, "integrity after the scenario")
    await database.close()
    checks.note("SQL-only key-value fixture owned by this consumer; a qualified KVSQLite consumer waits for Swift-KV's adapter.")
}

/// Ordered join, a windowed personal time-series report and an indexed document
/// filter, in raw SQL, each compared with an independent Swift computation.
func readQueries(_ checks: Checks, path: String) async throws {
    let seed = makeSeed()
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    try await database.write { (tx) throws(SQLiteError) in try loadSeed(seed, into: tx) }

    let (join, report, filtered, plan) = try await database.read { (tx) throws(SQLiteError) in
        (try tx.query("""
            SELECT p.name, d.id, d.title FROM documents AS d JOIN people AS p ON p.id = d.owner
            WHERE d.status = 'published' ORDER BY p.name, d.id
            """),
         try tx.query("""
            SELECT day, steps,
                   sum(steps) OVER w AS week_total,
                   count(*) OVER w AS week_days,
                   rank() OVER (ORDER BY steps DESC, day) AS best
            FROM measurements WHERE person = 3
            WINDOW w AS (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)
            ORDER BY day
            """),
         try tx.query("SELECT id FROM documents WHERE status = ? AND body ->> '$.score' >= ? ORDER BY id",
                      [.text("review"), .integer(50)]),
         try tx.query("EXPLAIN QUERY PLAN SELECT id FROM documents WHERE status = ? ORDER BY id", [.text("review")]))
    }

    // Join: the same rows in the same order from Swift.
    let names = Dictionary(uniqueKeysWithValues: seed.people.map { ($0.id, $0.name) })
    let expectedJoin = seed.documents.filter { $0.status == "published" }
        .map { (names[$0.owner]!, $0.id, $0.title) }
        .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
    let actualJoin = try join.map { (r) throws(SQLiteError) in (try r.text(0), try r.integer(1), try r.text(2)) }
    try checks.expect(actualJoin.count == expectedJoin.count && zip(actualJoin, expectedJoin).allSatisfy { $0 == $1 },
                      "ordered join equals the Swift join (\(actualJoin.count) rows)")

    // Window: rolling 7-day totals and the rank of each day.
    let mine = seed.measurements.filter { $0.person == 3 }.sorted { $0.day < $1.day }
    var expectedTotals: [Int64] = []
    for i in mine.indices { expectedTotals.append(mine[max(0, i - 6)...i].reduce(0) { $0 + $1.steps }) }
    let ranked = mine.sorted { ($0.steps, $1.day) > ($1.steps, $0.day) }
    let actualTotals = try report.map { (r) throws(SQLiteError) in try r.integer(2) }
    try checks.expect(report.count == 45 && actualTotals == expectedTotals, "rolling 7-day totals equal the Swift computation")
    let best = try report.first { (try? $0.integer(4)) == 1 }.map { (r) throws(SQLiteError) in try r.text(0) }
    try checks.expect(best == ranked.first?.day, "the best day ranks first")
    try checks.expect(try report.prefix(6).map { (r) throws(SQLiteError) in try r.integer(3) } == [1, 2, 3, 4, 5, 6],
                      "the first frame grows from one day")

    // Indexed document filter.
    let expectedIDs = seed.documents.filter { $0.status == "review" && $0.score >= 50 }.map(\.id)
    try checks.expect(try filtered.map { (r) throws(SQLiteError) in try r.integer(0) } == expectedIDs,
                      "document filter equals the Swift filter (\(expectedIDs.count) rows)")
    let planText = plan.compactMap { $0["detail"].flatMap { if case .text(let s) = $0 { s } else { nil } } }.joined(separator: " | ")
    try checks.expect(planText.contains("documents_by_status"), "the filter uses the generated-column index: \(planText)")
    await database.close()
}

/// Typed projections of the same reads with the existing row API: exact values,
/// SQL NULL versus a missing JSON member versus JSON null, and a duplicate label.
func typedProjections(_ checks: Checks, path: String) async throws {
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    try await database.write { (tx) throws(SQLiteError) in try loadSeed(makeSeed(), into: tx) }
    struct Summary: Equatable { var owner: String; var documents: Int64; var bestScore: Int64; var firstTitle: String }
    let (rows, members, duplicate) = try await database.read { (tx) throws(SQLiteError) in
        (try tx.query("""
            SELECT p.name AS owner, count(*) AS documents, max(d.body ->> '$.score') AS best_score,
                   min(d.title) AS first_title
            FROM documents AS d JOIN people AS p ON p.id = d.owner
            GROUP BY p.id ORDER BY documents DESC, p.id LIMIT 3
            """),
         try tx.queryRaw("""
            SELECT json_extract(j, '$.missing'), json_type(j, '$.missing'), json_type(j, '$.nothing'), j ->> '$.big'
            FROM (SELECT '{"nothing":null,"big":9007199254740993}' AS j)
            """),
         try tx.query("SELECT 1 AS a, 2 AS a"))
    }
    let summaries = try rows.map { (r) throws(SQLiteError) in
        Summary(owner: try r.text(0), documents: try r.integer(1), bestScore: try r.integer(2), firstTitle: try r.text(3))
    }
    let seed = makeSeed()
    let expected = Dictionary(grouping: seed.documents, by: \.owner)
        .map { owner, docs in
            Summary(owner: "Person \(owner)", documents: Int64(docs.count),
                    bestScore: Int64(docs.map(\.score).max()!), firstTitle: docs.map(\.title).min()!)
        }
        .sorted { ($0.documents, Int($1.owner.dropFirst(7))!) > ($1.documents, Int($0.owner.dropFirst(7))!) }
    try checks.expect(summaries == Array(expected.prefix(3)), "grouped projection maps to Swift values exactly")
    try checks.expect(members.first?.values == [.null, .null, .text(Array("null".utf8)), .integer(9_007_199_254_740_993)],
                      "absent member and JSON null stay distinguishable; integers above 2^53 stay exact")
    try checks.expect(duplicate.first?.columnNames == ["a", "a"] && duplicate.first?["a"] == .integer(1),
                      "a duplicate label is visible to the caller, and lookup by name takes the first")
    await database.close()
}

/// Managed invalidation: a live record query re-emits only after writes it can see.
func managedInvalidation(_ checks: Checks, path: String) async throws {
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    let store = SQLiteModelStore(database: database)
    var open = store.records(TaskRecord.self, where: .equals("done", 0)).makeAsyncIterator()
    try checks.expect(try await open.next()?.isEmpty == true, "initial snapshot is empty")
    try await store.writeRecords([.insert(TaskRecord(id: "t1", title: "write fixture", done: false))])
    try checks.expect(try await open.next()?.map(\.value.id) == ["t1"], "an insert invalidates the query")
    // A write the query can't see (other tables, or rows outside its filter) emits nothing:
    // the next emission is the completion of t1, not these.
    try await database.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO revisions VALUES (1, 'unrelated')") }
    try await store.writeRecords([.insert(TaskRecord(id: "t2", title: "already done", done: true))])
    let current = try await database.read { (tx) throws(SQLiteError) in try tx.fetch(TaskRecord.self, id: "t1") }
    guard let current else { throw CheckFailure(description: "t1 missing") }
    try await store.writeRecords([.update(TaskRecord(id: "t1", title: "write fixture", done: true), expecting: current.version)])
    try checks.expect(try await open.next()?.isEmpty == true, "completing t1 removes it; unrelated writes emitted nothing")
    await store.close()
}

/// Open and done task counts: an aggregate no record query can express.
struct TaskTotals: Sendable, Equatable {
    var open: Int64
    var done: Int64
}

func observedProjections(_ checks: Checks, path: String) async throws {
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: consumerMigrations)
    let store = SQLiteModelStore(database: database)
    let totals = store.projection(reading: ["tasks"]) { (tx) throws(SQLiteError) in
        let row = try tx.queryOne("SELECT count(*) FILTER (WHERE done = 0), count(*) FILTER (WHERE done = 1) FROM tasks")
        return TaskTotals(open: try row?.integer(0) ?? 0, done: try row?.integer(1) ?? 0)
    }
    var iterator = totals.makeAsyncIterator()
    guard let first = try await iterator.next() else { throw CheckFailure(description: "no first snapshot") }
    try checks.expect(first.value == TaskTotals(open: 0, done: 0), "the first element is the current result")
    try await store.writeRecords([.insert(TaskRecord(id: "t1", title: "write fixture", done: false)),
                                  .insert(TaskRecord(id: "t2", title: "review fixture", done: false))])
    guard let second = try await iterator.next() else { throw CheckFailure(description: "no second snapshot") }
    try checks.expect(second.value == TaskTotals(open: 2, done: 0), "a batch on a declared table leads to a new read")
    try checks.expect(second.sequence > first.sequence, "the snapshot names the revision it saw")
    // Neither of these emits: a write to an undeclared table, and a write that leaves the
    // aggregate unchanged. The next element is the completion of t1.
    try await database.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO revisions VALUES (1, 'unrelated')") }
    guard let t2 = try await database.read({ (tx) throws(SQLiteError) in try tx.fetch(TaskRecord.self, id: "t2") }) else {
        throw CheckFailure(description: "t2 missing")
    }
    try await store.writeRecords([.update(TaskRecord(id: "t2", title: "review the fixture", done: false), expecting: t2.version)])
    guard let t1 = try await database.read({ (tx) throws(SQLiteError) in try tx.fetch(TaskRecord.self, id: "t1") }) else {
        throw CheckFailure(description: "t1 missing")
    }
    try await store.writeRecords([.update(TaskRecord(id: "t1", title: "write fixture", done: true), expecting: t1.version)])
    guard let third = try await iterator.next() else { throw CheckFailure(description: "no third snapshot") }
    try checks.expect(third.value == TaskTotals(open: 1, done: 1),
                      "unchanged results and undeclared tables emitted nothing")
    // A write the store can't see shows up only after requestResync().
    try await database.write { (tx) throws(SQLiteError) in try tx.execute("UPDATE tasks SET done = 1 WHERE id = 't2'") }
    store.requestResync()
    guard let fourth = try await iterator.next() else { throw CheckFailure(description: "no snapshot after resync") }
    try checks.expect(fourth.value == TaskTotals(open: 0, done: 2), "requestResync() rereads after an outside write")
    try checks.expect(fourth.sequence >= third.sequence, "the sequence never decreases")
    await store.close()
}
