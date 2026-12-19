// SPDX-License-Identifier: Apache-2.0
// Canonical executable recipes for the swift-sqlite skill. Public API only.
// Every `// RECIPE id` marker is listed in references/recipes.md.
import Foundation
import JSON
import SQLiteSwift
import SQLiteSwiftJSON
import SQLiteSwiftModelContext
import SQLiteSwiftModels
import SQLiteSwiftTesting
import Synchronization

struct RecipeFailure: Error { let id: String }

func check(_ id: String, _ condition: Bool) throws {
    guard condition else { throw RecipeFailure(id: id) }
    print("KIT_CHECK \(id) passed")
}

/// The SQLiteError a throwing operation produced, or nil if it succeeded.
func sqliteError<T>(_ operation: () async throws -> T) async -> SQLiteError? {
    do {
        _ = try await operation()
        return nil
    } catch let error as SQLiteError {
        return error
    } catch {
        return nil
    }
}

/// A fresh directory for one recipe's database files.
func scratchPath(_ name: String) throws -> String {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("swift-sqlite-kit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent(name).path
}

let taskMigrations = [
    SQLiteMigration(version: 1, name: "tasks", sql: """
        CREATE TABLE tasks (
            id TEXT PRIMARY KEY,
            version INTEGER NOT NULL DEFAULT 1,
            state TEXT NOT NULL,
            payload BLOB NOT NULL
        );
        """)
]

// RECIPE open-migrate
func openAndMigrate() async throws {
    let path = try scratchPath("tasks.sqlite")
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: taskMigrations)
    let version = try await database.read { tx throws(SQLiteError) in try tx.scalar("PRAGMA user_version") }
    try check("migrated", version == .integer(1))
    await database.close()

    // Older code must not open a file that newer migrations already changed.
    let refused = await sqliteError { try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: []) }
    try check("schema-too-new", refused?.code == .schemaTooNew)
}

// RECIPE bound-values
func boundValues() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: taskMigrations)
    let hostile = "x'); DROP TABLE tasks; --"
    try await database.write { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO tasks (id, state, payload) VALUES (?, ?, ?)",
                       [.text(hostile), "working", .blob([1, 2, 3])])
    }
    let rows = try await database.read { tx throws(SQLiteError) in
        try tx.query("SELECT id, payload FROM tasks WHERE state = ?", ["working"],
                     limits: SQLiteQueryLimits(maxRows: 10))
    }
    try check("bound-text", rows.count == 1 && (try rows[0].text(0)) == hostile)
    try check("bound-blob", (try rows[0].blob(1)) == [1, 2, 3])
    let tooMany = await sqliteError {
        try await database.read { tx throws(SQLiteError) in
            try tx.query("SELECT 1 UNION ALL SELECT 2", limits: SQLiteQueryLimits(maxRows: 1))
        }
    }
    try check("never-truncated", tooMany?.code == .rowLimitExceeded)
    await database.close()
}

// RECIPE compare-and-set
func compareAndSet() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: taskMigrations)
    try await database.write { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO tasks (id, state, payload) VALUES ('t1', 'working', x'')")
    }
    let results = try await database.write { tx throws(SQLiteError) in
        (try tx.compareAndSet(table: "tasks", id: "t1", expectedVersion: 1,
                              assignments: [SQLiteAssignment("state", "completed")]),
         try tx.compareAndSet(table: "tasks", id: "t1", expectedVersion: 1,
                              assignments: [SQLiteAssignment("state", "failed")]),
         try tx.compareAndSet(table: "tasks", id: "t1", expectedVersion: 2,
                              assignments: [SQLiteAssignment("state", "cancelled")],
                              alsoRequire: .notIn("state", ["completed", "failed", "cancelled"])),
         try tx.compareAndSet(table: "tasks", id: "nope", expectedVersion: 1))
    }
    try check("cas-updated", results.0 == .updated(newVersion: 2))
    try check("cas-conflict", results.1 == .conflict(currentVersion: 2))
    try check("cas-guard", results.2 == .guardFailed(currentVersion: 2))
    try check("cas-not-found", results.3 == .notFound)
    await database.close()
}

// RECIPE keyset-paging
func keysetPaging() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: taskMigrations)
    try await database.write { tx throws(SQLiteError) in
        for index in 0..<25 {
            try tx.execute("INSERT INTO tasks (id, state, payload) VALUES (?, 'working', x'')",
                           [.text(String(format: "t%02d", index))])
        }
    }
    var cursor: SQLiteKeysetCursor?
    var seen: [String] = []
    repeat {
        let page = try await database.read { [cursor] tx throws(SQLiteError) in
            try tx.queryPage(table: "tasks", columns: ["id"], keyColumns: ["id"], after: cursor,
                             filter: .equals("state", "working"), limit: 10)
        }
        for row in page.rows { seen.append(try row.text(0)) }
        cursor = page.nextCursor
    } while cursor != nil
    try check("paged-all", seen.count == 25 && seen == seen.sorted() && Set(seen).count == 25)
    await database.close()
}

// RECIPE operation-limits
func operationLimits() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: [])
    let endless = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n"
    let late = await sqliteError {
        try await database.read(limits: SQLiteOperationLimits(timeout: .milliseconds(50))) { tx throws(SQLiteError) in
            try tx.scalar(endless)
        }
    }
    try check("deadline", late?.code == .deadlineExceeded)
    let costly = await sqliteError {
        try await database.read(limits: SQLiteOperationLimits(maxInstructions: 100_000)) { tx throws(SQLiteError) in
            try tx.scalar(endless)
        }
    }
    try check("instruction-budget", costly?.code == .instructionLimitExceeded)
    await database.close()
}

// RECIPE commit-outcome
func commitOutcome() async throws {
    let path = try scratchPath("outcome.sqlite")
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: taskMigrations)
    let key = UUID().uuidString  // chosen before the write, so it can be looked up after
    let outcome = await database.writeReportingOutcome { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO tasks (id, state, payload) VALUES (?, 'working', x'')", [.text(key)])
    }
    switch outcome {
    case .committed: try check("committed", true)
    case .notCommitted(let error): throw error
    case .unknown:
        // Only after .unknown: decide with a fresh read before telling anyone.
        _ = try await database.resolveCommit { tx throws(SQLiteError) in
            try tx.queryOne("SELECT 1 FROM tasks WHERE id = ?", [.text(key)]) != nil
        }
    }
    let durable = try await database.resolveCommit { tx throws(SQLiteError) in
        try tx.queryOne("SELECT 1 FROM tasks WHERE id = ?", [.text(key)]) != nil
    }
    try check("resolve-commit", durable)
    await database.close()
}

// RECIPE raw-bytes
func rawBytes() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: [])
    let stored: [UInt8] = [0x41, 0xFF, 0x00, 0x42]  // invalid UTF-8 with an embedded NUL
    let rows = try await database.write { tx throws(SQLiteError) in
        try tx.executeScript("CREATE TABLE docs (body TEXT)")
        try tx.executeRaw("INSERT INTO docs (body) VALUES (?)", [.text(stored)])
        return try tx.queryRaw("SELECT body FROM docs")
    }
    try check("raw-exact", rows.first?[0] == .text(stored))
    await database.close()
}

// RECIPE file-identity
func fileIdentity() async throws {
    let path = try scratchPath("identity.sqlite")
    var mine = SQLiteConfiguration(path: path)
    mine.fileIdentity = SQLiteFileIdentity(applicationID: 0x4B49_5431)  // "KIT1"
    await (try await SQLiteDatabase.open(mine, migrations: taskMigrations)).close()
    var other = SQLiteConfiguration(path: path)
    other.fileIdentity = SQLiteFileIdentity(applicationID: 0x4F54_4852)  // "OTHR"
    let refused = await sqliteError { try await SQLiteDatabase.open(other, migrations: taskMigrations) }
    try check("identity-refused", refused?.code == .fileIdentityMismatch)
}

// RECIPE error-codes
func errorCodes() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: taskMigrations)
    let insert: @Sendable (SQLiteTransaction) throws(SQLiteError) -> SQLiteChanges = { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO tasks (id, state, payload) VALUES ('dup', 'working', x'')")
    }
    try await database.write(insert)
    do {
        try await database.write(insert)
        throw RecipeFailure(id: "duplicate-accepted")
    } catch SQLiteError.Code.constraint {
        try check("catch-by-code", true)
    }
    do throws(SQLiteError) {
        try await database.write(insert)
    } catch {
        switch error.code {
        case .busy: throw RecipeFailure(id: "unexpected-busy")
        case .constraint: try check("switch-with-default", true)
        default: throw error  // new codes can arrive in minor releases
        }
    }
    await database.close()
}

// RECIPE conformance-kit
func conformanceKit() async throws {
    // In a consumer this belongs in a test target: @Test(arguments: SQLiteConformanceKit.Check.allCases).
    let kit = SQLiteConformanceKit(migrations: taskMigrations)
    for item in [SQLiteConformanceKit.Check.migrations, .compareAndSetConflict, .fileIdentity] {
        let result = await kit.run(item)
        try check("conformance-\(item)", result.outcome == .passed)
    }
}

// RECIPE records
struct Article: SQLiteRecord {
    var id: String
    var title: String
    var publishedAt: Date?

    static let idColumn = SQLiteColumn("id", \Article.id, .text)
    static let titleColumn = SQLiteColumn("title", \Article.title, .text)
    static let publishedColumn = SQLiteColumn("published_at", \Article.publishedAt, .optional(.unixMilliseconds))

    static let descriptor = SQLiteRecordDescriptor(
        table: "articles", key: idColumn, columns: titleColumn, publishedColumn
    ) { row throws(SQLiteError) in
        Article(id: try row.value(idColumn), title: try row.value(titleColumn),
                publishedAt: try row.value(publishedColumn))
    }
}

let articleMigrations = [
    SQLiteMigration(version: 1, name: "articles", sql: """
        CREATE TABLE articles (
            id TEXT PRIMARY KEY, title TEXT NOT NULL, published_at INTEGER,
            revision INTEGER NOT NULL CHECK (revision >= 1), incarnation BLOB NOT NULL);
        """),
    SQLiteModelSchema.migration(version: 2),
]

func records() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: articleMigrations)
    let draft = Article(id: "intro", title: "Hello", publishedAt: nil)
    let inserted = try await database.write { tx throws(SQLiteError) in
        try tx.verifySchema(for: Article.self)
        return try tx.insert(draft)
    }
    guard case .inserted(let first) = inserted else { throw RecipeFailure(id: "insert") }
    try check("record-inserted", first.version.revision == 1)

    let edited = Article(id: "intro", title: "Hello, again", publishedAt: nil)
    let (update, stale, duplicate) = try await database.write { tx throws(SQLiteError) in
        (try tx.update(edited, expecting: first.version),
         try tx.update(draft, expecting: first.version),  // read before the update
         try tx.insert(draft))
    }
    guard case .updated(let second) = update else { throw RecipeFailure(id: "update") }
    try check("record-updated", second.version.revision == 2 && second.value.title == "Hello, again")
    try check("record-stale-conflict", stale == .conflict(current: second))
    try check("record-duplicate-conflict", duplicate == .conflict(current: second))

    let gone = try await database.write { tx throws(SQLiteError) in
        (try tx.delete(Article.self, id: "intro", expecting: second.version),
         try tx.update(edited, expecting: second.version))
    }
    try check("record-deleted", gone.0 == .deleted && gone.1 == .missing)
    await database.close()
}

// RECIPE store-stream
func storeAndStream() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: articleMigrations)
    let store = SQLiteModelStore(database: database)
    let (initial, changes) = try await store.subscribe { tx throws(SQLiteError) in try tx.fetchAll(Article.self) }
    try check("stream-snapshot", initial.isEmpty)

    let a = Article(id: "a", title: "A", publishedAt: nil)
    let b = Article(id: "b", title: "B", publishedAt: Date(timeIntervalSince1970: 1_700_000_000))
    guard case .committed = try await store.writeRecords([.insert(a), .insert(b)]) else {
        throw RecipeFailure(id: "batch-commit")
    }
    // All or nothing: the duplicate rolls the new insert back too.
    let c = Article(id: "c", title: "C", publishedAt: nil)
    guard case .rolledBack(let failure) = try await store.writeRecords([.insert(c), .insert(a)]) else {
        throw RecipeFailure(id: "batch-rollback")
    }
    try check("batch-rolled-back", failure.index == 1)

    var events = changes.makeAsyncIterator()
    guard case .committed(let batch) = await events.next() else { throw RecipeFailure(id: "stream-event") }
    try check("stream-event", batch.sequence == 1 && batch.changes.compactMap { $0.id(as: Article.self) } == ["a", "b"])
    let count = try await database.read { tx throws(SQLiteError) in try tx.fetchAll(Article.self).count }
    try check("batch-atomic", count == 2)
    await store.close()
}

// RECIPE editing-context
@MainActor
func editingContext() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: articleMigrations)
    let store = SQLiteModelStore(database: database)
    try await store.writeRecords([.insert(Article(id: "intro", title: "Hello", publishedAt: nil))])
    let mine = SQLiteModelContext(store: store), theirs = SQLiteModelContext(store: store)

    guard let article = try await mine.find(Article.self, id: "intro"),
          let other = try await theirs.find(Article.self, id: "intro")
    else { throw RecipeFailure(id: "find") }
    try check("one-handle", try await mine.find(Article.self, id: "intro") === article)

    other.value.title = "Theirs"
    try check("save-theirs", try await theirs.save() == .saved(count: 1))
    article.value.title = "Mine"
    guard case .conflict = try await mine.save() else { throw RecipeFailure(id: "conflict") }
    try check("conflict-keeps-edit", article.state == .conflicted && article.value.title == "Mine"
              && article.remote?.value.title == "Theirs")

    try article.keepLocal()  // explicit decision; the next save is still conditional
    try check("save-after-resolve", try await mine.save() == .saved(count: 1) && article.state == .clean)
    await store.close()
}

// RECIPE backup-maintenance
func backupAndMaintenance() async throws {
    let path = try scratchPath("live.sqlite")
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: taskMigrations)
    try await database.write { tx throws(SQLiteError) in
        for i in 0..<500 {
            try tx.execute("INSERT INTO tasks (id, state, payload) VALUES (?, 'done', ?)",
                           [.text("t\(i)"), .blob([UInt8](repeating: 7, count: 256))])
        }
    }
    let backupPath = try scratchPath("backup.sqlite")
    let final = try await database.backup(to: backupPath, pagesPerStep: 16,
                                          limits: SQLiteOperationLimits(timeout: .seconds(30)))
    try check("backup-complete", final.copiedPages == final.totalPages && final.totalPages > 0)
    let again = await sqliteError { try await database.backup(to: backupPath) }
    try check("backup-never-overwrites", again?.code == .invalidArgument)
    try await database.vacuum(into: try scratchPath("compact.sqlite"))
    try check("quick-check", try await database.quickCheck().isIntact)
    try await database.optimize()
    await database.close()

    let copy = try await SQLiteDatabase.open(SQLiteConfiguration(path: backupPath), migrations: taskMigrations)
    let rows = try await copy.read { tx throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM tasks") }
    try check("backup-readable", rows == .integer(500))
    try check("backup-intact", try await copy.integrityCheck().isIntact)
    await copy.close()
}

// RECIPE observer
final class OperationLog: SQLiteObserver {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }

    func operationDidFinish(_ report: SQLiteOperationReport, context: Void) {
        let outcome = switch report.outcome {
        case .succeeded: "ok"
        case .rolledBack: "rolled back"
        case .failed(let error): "failed \(error.code)"
        }
        lines.withLock { $0.append("\(report.operation.kind) \(outcome)") }
    }
}

func observeOperations() async throws {
    let log = OperationLog()
    var configuration = SQLiteConfiguration.inMemory()
    configuration.observer = log
    let database = try await SQLiteDatabase.open(configuration, migrations: taskMigrations)
    let insert: @Sendable (SQLiteTransaction) throws(SQLiteError) -> SQLiteChanges = { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO tasks (id, state, payload) VALUES ('a', 'working', x'')")
    }
    try await database.write(insert)
    _ = await sqliteError { try await database.write(insert) }
    _ = try await database.read { tx throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM tasks") }
    await database.close()
    try check("observed", log.all == ["write ok", "write failed constraint", "read ok"])
}

// RECIPE fault-injection
func faultInjection() async throws {
    // In a consumer this belongs in a test target: SQLiteSwiftTesting is test-only.
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: taskMigrations)
    try await database.injectFault(.commitOutcomeUnknown)
    let key = UUID().uuidString
    let outcome = await database.writeReportingOutcome { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO tasks (id, state, payload) VALUES (?, 'working', x'')", [.text(key)])
    }
    guard case .unknown = outcome else { throw RecipeFailure(id: "fault-not-injected") }
    let durable = try await database.resolveCommit { tx throws(SQLiteError) in
        try tx.queryOne("SELECT 1 FROM tasks WHERE id = ?", [.text(key)]) != nil
    }
    try check("unknown-resolved-not-durable", !durable)
    await database.close()
}

// RECIPE migration-checksums
func migrationChecksums() async throws {
    let path = try scratchPath("checked.sqlite")
    var configuration = SQLiteConfiguration(path: path)
    configuration.verifiesMigrationChecksums = true
    await (try await SQLiteDatabase.open(configuration, migrations: taskMigrations)).close()
    let edited = [SQLiteMigration(version: 1, name: "tasks", sql: "CREATE TABLE tasks (id TEXT PRIMARY KEY);")]
    let refused = await sqliteError { try await SQLiteDatabase.open(configuration, migrations: edited) }
    try check("edited-migration-refused", refused?.code == .migrationModified)
}

// RECIPE live-records
func liveRecords() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: articleMigrations)
    let store = SQLiteModelStore(database: database)
    var drafts = store.records(Article.self, where: .equals("title", "Draft")).makeAsyncIterator()
    try check("live-initial", try await drafts.next()?.isEmpty == true)
    try await store.writeRecords([.insert(Article(id: "other", title: "Published", publishedAt: nil))])  // outside the filter
    try await store.writeRecords([.insert(Article(id: "d1", title: "Draft", publishedAt: nil))])
    try check("live-update", try await drafts.next()?.map(\.value.id) == ["d1"])  // no emission in between
    await store.close()
}

// RECIPE resume-after-restart
let loggedMigrations = articleMigrations + [SQLiteModelSchema.changeLogMigration(version: 3)]

func resumeAfterRestart() async throws {
    let path = try scratchPath("resume.sqlite")
    let first = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: loggedMigrations)
    let store = SQLiteModelStore(database: first, changeLog: .retain(batches: 1_000))
    for id in ["a", "b", "c"] {
        try await store.writeRecords([.insert(Article(id: id, title: id, publishedAt: nil))])
    }
    await store.close()
    let lastProcessed: Int64 = 1  // persisted by the consumer with its own progress

    let second = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: loggedMigrations)
    let resumed = SQLiteModelStore(database: second, changeLog: .retain(batches: 1_000))
    var events = try await resumed.subscribe(after: lastProcessed).makeAsyncIterator()
    var sequences: [Int64] = []
    for _ in 0..<2 {
        guard case .committed(let batch) = await events.next() else { throw RecipeFailure(id: "resume") }
        sequences.append(batch.sequence)
    }
    try check("resumed-exactly", sequences == [2, 3])
    await resumed.close()
}

// RECIPE custom-sql
func customSQL() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: articleMigrations)
    let tagged = try await database.write { tx throws(SQLiteError) in
        _ = try tx.insert(Article(id: "a", title: "Zeta", publishedAt: nil))
        _ = try tx.insert(Article(id: "b", title: "Alpha", publishedAt: nil))
        try tx.executeScript("""
            CREATE TABLE tags (article_id TEXT NOT NULL, tag TEXT NOT NULL);
            INSERT INTO tags VALUES ('a', 'swift'), ('b', 'swift');
            """)
        return try tx.fetchAll(Article.self, sql: """
            SELECT a.* FROM articles a JOIN tags t ON t.article_id = a.id
            WHERE t.tag = ? ORDER BY a.title
            """, ["swift"])
    }
    try check("custom-sql", tagged.map(\.value.title) == ["Alpha", "Zeta"])
    await database.close()
}

// RECIPE json-sql
let documentMigrations = [
    SQLiteMigration(version: 1, name: "docs", sql: """
        CREATE TABLE docs (id INTEGER PRIMARY KEY, body BLOB NOT NULL CHECK (json_valid(body, 8)));
        CREATE INDEX docs_status ON docs (body ->> '$.status');
        """)
]

func jsonInSQL() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: documentMigrations)
    try await database.write { tx throws(SQLiteError) in
        for json in [#"{"status":"open","tags":["swift"],"n":9007199254740993}"#, #"{"status":"done","tags":[]}"#] {
            try tx.execute("INSERT INTO docs (body) VALUES (jsonb(?))", [.text(json)])  // bound, never pasted
        }
    }
    let (open, tagged, n) = try await database.read { tx throws(SQLiteError) in
        (try tx.query("SELECT id FROM docs WHERE body ->> '$.status' = ?", ["open"]),
         try tx.query("SELECT DISTINCT d.id FROM docs d, json_each(d.body, '$.tags') t WHERE t.value = ?", ["swift"]),
         try tx.scalar("SELECT body ->> '$.n' FROM docs WHERE id = 1"))
    }
    try check("json-path-filter", open.count == 1)
    try check("json-array-search", tagged.count == 1)
    try check("json-exact-integer", n == .integer(9_007_199_254_740_993))
    await database.close()
}

// RECIPE json-predicates
func jsonPredicates() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: documentMigrations)
    try await database.write { tx throws(SQLiteError) in
        for json in [#"{"status":"open","tags":["swift","sqlite"],"n":3}"#, #"{"status":"open","tags":["web"],"n":1}"#,
                     #"{"status":"done","tags":["swift"],"n":5}"#] {
            try tx.execute("INSERT INTO docs (body) VALUES (jsonb(?))", [.text(json)])
        }
    }
    // A checked path literal, so the index on '$.status' is used; values are bound.
    let filter: SQLitePredicate = .and([
        .equals("body", path: "$.status", "open"),
        .contains("body", path: "$.tags", "swift"),
        .greaterThan("body", path: "$.n", 2),
    ])
    let page = try await database.read { tx throws(SQLiteError) in
        try tx.queryPage(table: "docs", columns: ["id"], keyColumns: ["id"], filter: filter, limit: 10)
    }
    try check("json-predicates", try page.rows.map { try $0.integer(0) } == [1])
    let unsafe = await sqliteError {
        try await database.read { tx throws(SQLiteError) in
            try tx.queryPage(table: "docs", columns: ["id"], keyColumns: ["id"],
                             filter: .equals("body", path: "$.a'b", "x"), limit: 10)
        }
    }
    try check("json-path-checked", unsafe?.code == .invalidArgument)
    await database.close()
}

// RECIPE canonical-json
struct SignedDocument: SQLiteRecord {
    var id: String
    var body: JSON

    static let idColumn = SQLiteColumn("id", \SignedDocument.id, .text)
    // RFC 8785 bytes in a BLOB: equal JSON values give equal bytes (trait SwiftJSON).
    static let bodyColumn = SQLiteColumn("body", \SignedDocument.body, .canonicalJSON)
    static let descriptor = SQLiteRecordDescriptor(table: "signed", key: idColumn, columns: bodyColumn) {
        row throws(SQLiteError) in
        SignedDocument(id: try row.value(idColumn), body: try row.value(bodyColumn))
    }
}

let signedMigrations = [
    SQLiteMigration(version: 1, name: "signed", sql: """
        CREATE TABLE signed (
            id TEXT PRIMARY KEY, body BLOB NOT NULL,
            revision INTEGER NOT NULL CHECK (revision >= 1), incarnation BLOB NOT NULL);
        """),
    SQLiteModelSchema.migration(version: 2),
]

func canonicalJSON() async throws {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: signedMigrations)
    let a = SignedDocument(id: "a", body: try JSON.parse(#"{"b":2,"a":[1,"x"]}"#))
    let b = SignedDocument(id: "b", body: try JSON.parse(#"{ "a": [1, "x"], "b": 2 }"#))
    try await database.write { tx throws(SQLiteError) in
        try tx.verifySchema(for: SignedDocument.self)
        _ = try tx.insert(a)
        _ = try tx.insert(b)
    }
    let (distinct, bytes, stored) = try await database.read { tx throws(SQLiteError) in
        (try tx.scalar("SELECT count(DISTINCT body) FROM signed"),
         try tx.scalar("SELECT body FROM signed WHERE id = 'a'"),
         try tx.fetch(SignedDocument.self, id: "b"))
    }
    try check("canonical-equal-bytes", distinct == .integer(1))
    try check("canonical-bytes", bytes == .blob(Array(#"{"a":[1,"x"],"b":2}"#.utf8)))
    try check("canonical-round-trip", stored?.value.body == a.body)
    // A number canonical JSON can't spell exactly is refused, not rounded.
    let tooPrecise = SignedDocument(id: "n", body: try JSON.parse(#"{"n":9007199254740993}"#))
    let refused = await sqliteError {
        try await database.write { tx throws(SQLiteError) in _ = try tx.insert(tooPrecise) }
    }
    try check("canonical-exact", refused?.code == .invalidArgument)
    await database.close()
}

// RECIPE sealed-source
let siteMigrations = [
    SQLiteMigration(version: 1, name: "articles", sql: """
        CREATE TABLE articles (id INTEGER PRIMARY KEY, title TEXT NOT NULL, tags TEXT NOT NULL);
        CREATE TABLE drafts (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
        """)
]

func sealedSource() async throws {
    // Write in a private staging directory: rollback store, then seal with vacuum(into:).
    let staging = try scratchPath("staging.sqlite")
    let artifact = URL(fileURLWithPath: staging).deletingLastPathComponent().appendingPathComponent("site.sqlite").path
    let store = try await SQLiteDatabase.open(.rollbackStore(path: staging), migrations: siteMigrations)
    try await store.write { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO articles VALUES (?, ?, ?)", [.integer(1), .text("Caf\u{E9}"), .text(#"["swift","sqlite"]"#)])
        try tx.execute("INSERT INTO drafts VALUES (?, ?)", [.integer(1), .text("unpublished")])
    }
    try await store.vacuum(into: artifact)  // rollback mode, synced before it returns
    await store.close()

    // Read the sealed file confined: SELECT only, declared tables only.
    var configuration = SQLiteSourceConfiguration(path: artifact, mode: .immutable)
    configuration.confinement.tables = .only(["articles"])
    let source = try await SQLiteSource.open(configuration)
    try check("source-intact", try await source.quickCheck().isIntact)
    let (rows, tagged) = try await source.read { tx throws(SQLiteError) in  // one snapshot
        (try tx.queryRaw("SELECT id, title FROM articles ORDER BY id", []),
         try tx.scalar("SELECT count(*) FROM articles, json_each(articles.tags) WHERE json_each.value = 'swift'"))
    }
    try check("source-exact", rows.first?[1] == .text(Array("Caf\u{E9}".utf8)))
    try check("source-json-each", tagged == .integer(1))
    // An undeclared table, a write and a pragma are refused, not run.
    for sql in ["SELECT body FROM drafts", "DELETE FROM articles", "PRAGMA user_version"] {
        let refused = await sqliteError {
            try await source.read { tx throws(SQLiteError) in try tx.queryRaw(sql, []) }
        }
        try check("source-refused", refused?.code == .notAuthorized)
    }
    await source.close()

    // .immutable requires rollback mode: a WAL database is refused at open.
    let wal = try scratchPath("wal.sqlite")
    await (try await SQLiteDatabase.open(SQLiteConfiguration(path: wal), migrations: siteMigrations)).close()
    let refused = await sqliteError { try await SQLiteSource.open(SQLiteSourceConfiguration(path: wal, mode: .immutable)) }
    try check("source-wal-refused", refused?.code == .settingMismatch)
}

// RECIPE image-source
func imageSource() async throws {
    // Seal a small database as in sealed-source, then take its bytes into memory.
    let staging = try scratchPath("staging.sqlite")
    let artifact = URL(fileURLWithPath: staging).deletingLastPathComponent().appendingPathComponent("site.sqlite").path
    let store = try await SQLiteDatabase.open(.rollbackStore(path: staging), migrations: siteMigrations)
    try await store.write { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO articles VALUES (?, ?, ?)", [.integer(1), .text("Caf\u{E9}"), .text(#"["swift"]"#)])
        try tx.execute("INSERT INTO drafts VALUES (?, ?)", [.integer(1), .text("unpublished")])
    }
    try await store.vacuum(into: artifact)
    await store.close()
    let bytes = try Data(contentsOf: URL(fileURLWithPath: artifact))

    // Bound the size before anything is copied, then read from memory: no file is touched.
    let image = try SQLiteImage(bytes: bytes, maxBytes: 16 * 1024 * 1024)
    var configuration = SQLiteSourceConfiguration(image: image)
    configuration.confinement.tables = .only(["articles"])
    let source = try await SQLiteSource.open(configuration)
    try check("image-intact", try await source.quickCheck().isIntact)
    let title = try await source.read { tx throws(SQLiteError) in
        try tx.scalar("SELECT title FROM articles WHERE id = 1")
    }
    try check("image-exact", title == .text("Caf\u{E9}"))
    for sql in ["SELECT body FROM drafts", "DELETE FROM articles"] {
        let refused = await sqliteError {
            try await source.read { tx throws(SQLiteError) in try tx.queryRaw(sql, []) }
        }
        try check("image-refused", refused?.code == .notAuthorized)
    }
    await source.close()

    // Too large is refused before copying; bytes that aren't a database before SQLite sees them.
    let tooBig = await sqliteError { try SQLiteImage(bytes: bytes, maxBytes: 1024) }
    try check("image-too-big", tooBig?.code == .tooBig)
    let garbage = await sqliteError { try SQLiteImage(bytes: [UInt8](repeating: 0x42, count: 4096)) }
    try check("image-not-a-database", garbage?.code == .corrupt)
}

@main
enum SwiftSQLiteKit {
    static func main() async throws {
        try await openAndMigrate()
        try await boundValues()
        try await compareAndSet()
        try await keysetPaging()
        try await operationLimits()
        try await commitOutcome()
        try await rawBytes()
        try await fileIdentity()
        try await errorCodes()
        try await conformanceKit()
        try await records()
        try await storeAndStream()
        try await editingContext()
        try await backupAndMaintenance()
        try await observeOperations()
        try await faultInjection()
        try await migrationChecksums()
        try await liveRecords()
        try await resumeAfterRestart()
        try await customSQL()
        try await jsonInSQL()
        try await jsonPredicates()
        try await canonicalJSON()
        try await sealedSource()
        try await imageSource()
        print("KIT_RECIPES all passed")
    }
}
