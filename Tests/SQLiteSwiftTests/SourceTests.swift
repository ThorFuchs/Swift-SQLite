// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// A small blog database: the tables an acquisition reads, plus one it must not.
let blogMigrations: [SQLiteMigration] = [
    SQLiteMigration(version: 1, name: "blog", sql: """
        CREATE TABLE authors (id TEXT PRIMARY KEY, name TEXT NOT NULL, profile TEXT);
        CREATE TABLE tags (id TEXT PRIMARY KEY, label TEXT NOT NULL);
        CREATE TABLE secrets (token TEXT);
        CREATE VIEW author_names AS SELECT id, name FROM authors;
        INSERT INTO authors VALUES ('ada', 'Ada', '{"langs":["swift","c"],"posts":3}'),
                                   ('bo', 'Bo', '{"langs":["sql"],"posts":1}');
        INSERT INTO tags VALUES ('swift', 'Swift'), ('sqlite', 'SQLite');
        INSERT INTO secrets VALUES ('hunter2');
        """)
]

/// Creates the blog database (WAL) and a sealed copy (`vacuum(into:)`).
func makeBlog(_ directory: SQLiteTemporaryDirectory) async throws -> (live: String, sealed: String) {
    let live = directory.file("blog.sqlite")
    let sealed = directory.file("sealed.sqlite")
    let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: live), migrations: blogMigrations)
    try await database.vacuum(into: sealed)
    await database.close()
    return (live, sealed)
}

func headerBytes(_ path: String) throws -> [UInt8] {
    Array(try Data(contentsOf: URL(fileURLWithPath: path)).prefix(100))
}

func openSource(
    _ path: String, _ mode: SQLiteSourceMode, configure: (inout SQLiteSourceConfiguration) -> Void = { _ in }
) async throws(SQLiteError) -> SQLiteSource {
    var configuration = SQLiteSourceConfiguration(path: path, mode: mode)
    configure(&configuration)
    return try await SQLiteSource.open(configuration)
}

@Suite("Read-only sources", .tags(.source), .timeLimit(.minutes(2)))
struct SourceTests {
    @Test("An immutable source reads related tables in one transaction and touches only its file")
    func immutableAcquisition() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        let header = try headerBytes(sealed)
        #expect(header[18] == 1 && header[19] == 1)  // vacuum(into:) writes a rollback-mode file
        let before = try Data(contentsOf: URL(fileURLWithPath: sealed))

        let source = try await openSource(sealed, .immutable)
        let (authors, tags) = try await source.read { (tx) throws(SQLiteError) in
            (try tx.queryRaw("SELECT id, name FROM authors ORDER BY id", []),
             try tx.queryRaw("SELECT id, label FROM tags ORDER BY id", []))
        }
        #expect(authors.map { $0.values } == [[.text(Array("ada".utf8)), .text(Array("Ada".utf8))],
                                              [.text(Array("bo".utf8)), .text(Array("Bo".utf8))]])
        #expect(tags.count == 2)
        let settings = try await source.effectiveSettings()
        #expect(settings.journalMode == "delete")
        #expect(settings.trustedSchema == false)
        #expect(settings.mmapSize == 0)
        await source.close()
        #expect(source.workerExited)

        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("sealed") }
        #expect(files == ["sealed.sqlite"])  // no -wal, -shm or journal
        #expect(try Data(contentsOf: URL(fileURLWithPath: sealed)) == before)
    }

    @Test("An immutable source refuses a WAL file before SQLite opens it")
    func immutableRefusesWAL() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (live, _) = try await makeBlog(directory)
        let before = try Data(contentsOf: URL(fileURLWithPath: live))
        let error = await caught { try await openSource(live, .immutable) }
        #expect(code(error) == .settingMismatch)
        #expect(error?.setting?.name == "journal_mode" && error?.setting?.actual == "wal")
        #expect(try Data(contentsOf: URL(fileURLWithPath: live)) == before)
    }

    @Test("Missing files, symbolic links and non-databases are refused; nothing is created")
    func refusedFiles() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        let manager = FileManager.default
        for mode in [SQLiteSourceMode.live, .immutable] {
            let missing = directory.file("missing-\(mode).sqlite")
            #expect(code(await caught { try await openSource(missing, mode) }) == .cantOpen)
            #expect(!manager.fileExists(atPath: missing))

            let link = directory.file("link-\(mode).sqlite")
            try manager.createSymbolicLink(atPath: link, withDestinationPath: sealed)
            #expect(code(await caught { try await openSource(link, mode) }) == .cantOpen)

            let text = directory.file("text-\(mode).sqlite")
            try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: text))
            #expect(code(await caught { try await openSource(text, mode) }) == .corrupt)
        }
        let empty = directory.file("empty.sqlite")
        try Data().write(to: URL(fileURLWithPath: empty))
        #expect(code(await caught { try await openSource(empty, .immutable) }) == .corrupt)
    }

    @Test("Paths with URI characters open as the file they name")
    func uriCharactersInPath() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        let odd = directory.file("a b?c#d%20e&f.sqlite")
        try FileManager.default.copyItem(atPath: sealed, toPath: odd)
        let source = try await openSource(odd, .immutable)
        let count = try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM tags") }
        #expect(count == .integer(2))
        await source.close()
    }

    @Test("A live source sees one snapshot per read while a writer commits")
    func liveSnapshot() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("blog.sqlite")
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: blogMigrations)
        let source = try await openSource(path, .live)
        let latch = SQLiteTestLatch()
        let reading = Task {
            try await source.read { (tx) throws(SQLiteError) -> (SQLiteValue?, SQLiteValue?) in
                let authors = try tx.scalar("SELECT count(*) FROM authors")
                latch.blockingWait()
                let tags = try tx.scalar("SELECT count(*) FROM tags")
                return (authors, tags)
            }
        }
        #expect(await latch.waitUntilEntered())
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("INSERT INTO authors VALUES ('cy', 'Cy', NULL)")
            try tx.execute("INSERT INTO tags VALUES ('web', 'Web')")
        }
        latch.open()
        let (authors, tags) = try await reading.value
        #expect(authors == .integer(2) && tags == .integer(2))  // both from the snapshot before the write
        let now = try await source.read { (tx) throws(SQLiteError) in
            (try tx.scalar("SELECT count(*) FROM authors"), try tx.scalar("SELECT count(*) FROM tags"))
        }
        #expect(now.0 == .integer(3) && now.1 == .integer(3))
        #expect(try await source.effectiveSettings().journalMode == "wal")
        await source.close()
        await database.close()
    }

    @Test("A live source on a WAL file without sidecars in a read-only directory reads or fails typed")
    func liveWithoutSidecars() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (live, _) = try await makeBlog(directory)
        let manager = FileManager.default
        try? manager.removeItem(atPath: live + "-wal")
        try? manager.removeItem(atPath: live + "-shm")
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        do {
            let source = try await openSource(live, .live)
            let count = try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM authors") }
            #expect(count == .integer(2))
            await source.close()
        } catch let error as SQLiteError {
            // Never a silent fallback: a typed SQLite error.
            #expect(error.resultCode != nil, "\(error)")
        }
    }

    @Test("A source requires finite limits")
    func finiteLimits() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        for limits in [SQLiteOperationLimits.unlimited, .init(timeout: .seconds(1)), .init(maxInstructions: 1_000)] {
            let error = await caught { try await openSource(sealed, .immutable) { $0.operationLimits = limits } }
            #expect(code(error) == .invalidConfiguration)
        }
        let source = try await openSource(sealed, .immutable)
        let unbounded = await caught {
            try await source.read(limits: .init(timeout: .seconds(1))) { (tx) throws(SQLiteError) in try tx.scalar("SELECT 1") }
        }
        #expect(code(unbounded) == .invalidArgument)
        let runaway = await caught {
            try await source.read(limits: .init(timeout: .seconds(10), maxInstructions: 100_000)) { (tx) throws(SQLiteError) in
                try tx.scalar("WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT count(*) FROM r")
            }
        }
        #expect(code(runaway) == .instructionLimitExceeded)
        let tooMany = await caught {
            try await source.read { (tx) throws(SQLiteError) in
                try tx.query("SELECT id FROM authors", [], limits: SQLiteQueryLimits(maxRows: 1))
            }
        }
        #expect(code(tooMany) == .rowLimitExceeded)
        // The source still works after each stop.
        #expect(try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM tags") } == .integer(2))
        await source.close()
    }

    @Test("Reads after close throw closed")
    func closed() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        let source = try await openSource(sealed, .immutable)
        await source.close()
        await source.close()
        let error = await caught { try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT 1") } }
        #expect(code(error) == .closed)
    }

    @Test("A file identity is checked, never written")
    func fileIdentity() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("id.sqlite")
        let sealed = directory.file("id-sealed.sqlite")
        var configuration = SQLiteConfiguration(path: path)
        configuration.fileIdentity = SQLiteFileIdentity(applicationID: 0x424C_4F47)
        let database = try await SQLiteDatabase.open(configuration, migrations: blogMigrations)
        try await database.vacuum(into: sealed)
        await database.close()

        let source = try await openSource(sealed, .immutable) {
            $0.fileIdentity = SQLiteFileIdentity(applicationID: 0x424C_4F47)
        }
        await source.close()
        let wrong = await caught {
            try await openSource(sealed, .immutable) { $0.fileIdentity = SQLiteFileIdentity(applicationID: 7) }
        }
        #expect(code(wrong) == .fileIdentityMismatch)
        let (_, unmarked) = try await makeBlog(directory)
        let notAdopted = await caught {
            try await openSource(unmarked, .immutable) {
                $0.fileIdentity = SQLiteFileIdentity(applicationID: 7, adoptsUnmarkedFiles: true)
            }
        }
        #expect(code(notAdopted) == .fileIdentityMismatch)
    }
}

@Suite("Confinement", .tags(.source), .timeLimit(.minutes(2)))
struct ConfinementTests {
    /// Runs one statement on a confined source and returns its error.
    private func refusal(
        _ sql: String, on source: SQLiteSource, file: String = #fileID, line: Int = #line
    ) async -> SQLiteError? {
        await caught { try await source.read { (tx) throws(SQLiteError) in try tx.queryRaw(sql, []) } }
    }

    @Test("Writes, schema changes, ATTACH, PRAGMA, transactions and unknown functions are refused")
    func refusals() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (live, sealed) = try await makeBlog(directory)
        let liveBefore = try Data(contentsOf: URL(fileURLWithPath: live))
        for (path, mode) in [(sealed, SQLiteSourceMode.immutable), (live, .live)] {
            let source = try await openSource(path, mode)
            let refused: [(String, String)] = [
                ("INSERT INTO tags VALUES ('x', 'X')", "INSERT on tags"),
                ("UPDATE tags SET label = 'x'", "UPDATE on tags"),
                ("DELETE FROM tags", "DELETE on tags"),
                ("CREATE TABLE t (x)", "schema change"),
                ("CREATE TEMP TABLE t (x)", "schema change"),
                ("DROP TABLE tags", "schema change"),
                ("ALTER TABLE tags ADD COLUMN x", "ALTER TABLE"),
                ("ATTACH DATABASE ':memory:' AS other", "ATTACH"),
                ("PRAGMA user_version", "PRAGMA user_version"),
                ("PRAGMA journal_mode = DELETE", "PRAGMA journal_mode"),
                ("PRAGMA query_only = OFF", "PRAGMA query_only"),
                ("SELECT * FROM pragma_table_info('tags')", "pragma_table_info"),
                ("BEGIN IMMEDIATE", "transaction control"),
                ("SAVEPOINT s", "SAVEPOINT"),
                ("SELECT load_extension('x')", "load_extension()"),
                ("SELECT random()", "random()"),
                ("SELECT sqlite_version()", "sqlite_version()"),
                ("ANALYZE", "schema change"),
                ("VACUUM", ""),
            ]
            for (sql, expected) in refused {
                let error = await refusal(sql, on: source)
                // VACUUM is refused by query_only; load_extension may not exist at all.
                let refusedOtherwise = (sql == "VACUUM" || sql.contains("load_extension")) && error != nil
                #expect(code(error) == .notAuthorized || refusedOtherwise, "\(sql): \(String(describing: error))")
                if !expected.isEmpty, code(error) == .notAuthorized {
                    #expect(error?.reason?.contains(expected) == true, "\(sql): \(error?.reason ?? "nil")")
                }
            }
            // The source keeps working, and nothing was written.
            let count = try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM tags") }
            #expect(count == .integer(2))
            await source.close()
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: live)) == liveBefore)
    }

    @Test("Declared tables, views, JSON operators and json_each are permitted; others are refused")
    func declaredAuthority() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        let source = try await openSource(sealed, .immutable) {
            $0.confinement.tables = .only(["Authors", "TAGS", "author_names"])
        }
        let rows = try await source.read { (tx) throws(SQLiteError) in
            (try tx.queryRaw("SELECT name FROM author_names ORDER BY id", []),
             try tx.query("SELECT a.id FROM authors a, json_each(a.profile, '$.langs') l WHERE l.value = ? ORDER BY a.id", ["swift"]),
             try tx.scalar("SELECT sum(profile ->> '$.posts') FROM authors"),
             try tx.scalar("SELECT count(*) FROM tags WHERE upper(label) LIKE 'S%'"))
        }
        #expect(rows.0.count == 2)
        #expect(try rows.1.map { try $0.text(0) } == ["ada"])
        #expect(rows.2 == .integer(4))
        #expect(rows.3 == .integer(2))

        let secret = await refusal("SELECT token FROM secrets", on: source)
        #expect(code(secret) == .notAuthorized)
        #expect(secret?.reason?.contains("READ of table secrets") == true)
        let schema = await refusal("SELECT sql FROM sqlite_schema", on: source)
        #expect(code(schema) == .notAuthorized)
        await source.close()

        // A function the query needs can be declared.
        let withRandom = try await openSource(sealed, .immutable) { $0.confinement.functions.insert("RANDOM") }
        _ = try await withRandom.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT random()") }
        await withRandom.close()
    }

    @Test("allInMain reads every table but no eponymous virtual table")
    func allInMain() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        let source = try await openSource(sealed, .immutable)
        let token = try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT token FROM secrets") }
        #expect(token == .text("hunter2"))
        let schema = try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM sqlite_schema") }
        #expect(schema != nil)
        let temp = await refusal("SELECT * FROM temp.sqlite_schema", on: source)
        #expect(code(temp) == .notAuthorized)
        await source.close()
    }

    @Test("The authorizer also refuses a statement SQLite prepares again after a schema change")
    func reprepare() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("blog.sqlite")
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: blogMigrations)
        let source = try await openSource(path, .live) { $0.confinement.tables = .only(["authors", "author_names"]) }
        let sql = "SELECT name FROM author_names ORDER BY id"
        let first = try await source.read { (tx) throws(SQLiteError) in try tx.queryRaw(sql, []) }
        #expect(first.count == 2)
        // The writer replaces the view with one that calls an undeclared function. The
        // source's cached statement is prepared again on its next step.
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("DROP VIEW author_names")
            try tx.execute("CREATE VIEW author_names AS SELECT id, sqlite_version() AS name FROM authors")
        }
        let error = await refusal(sql, on: source)
        #expect(code(error) == .notAuthorized, "\(String(describing: error))")
        #expect(error?.reason?.contains("sqlite_version()") == true, "\(String(describing: error))")
        await source.close()
        await database.close()
    }

    @Test("Engine limits apply and invalid policies are refused")
    func engineLimits() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        // The SQL length limit also bounds the schema's own statements.
        let source = try await openSource(sealed, .immutable) { $0.confinement.engineLimits.sqlLength = 200 }
        let long = "SELECT 1 " + String(repeating: "+ 1 ", count: 60)
        #expect(code(await refusal(long, on: source)) == .tooBig)
        #expect(try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT 1") } == .integer(1))
        await source.close()

        let zero = await caught { try await openSource(sealed, .immutable) { $0.confinement.engineLimits.columns = 0 } }
        #expect(code(zero) == .invalidConfiguration)
        let loader = await caught {
            try await openSource(sealed, .immutable) { $0.confinement.functions.insert("load_extension") }
        }
        #expect(code(loader) == .invalidConfiguration)
    }
}
