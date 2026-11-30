// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// "café" spelled with a precomposed é (U+00E9) and with e + combining acute
/// (U+0301): equal as Swift strings, different bytes and different identifiers
/// for SQLite.
private let composed = "caf\u{E9}"
private let decomposed = "cafe\u{301}"

private func sealedDatabase(_ directory: SQLiteTemporaryDirectory, _ sql: String) async throws -> String {
    let staging = directory.file("staging.sqlite")
    let sealed = directory.file("sealed.sqlite")
    let database = try await SQLiteDatabase.open(
        .rollbackStore(path: staging), migrations: [SQLiteMigration(version: 1, name: "fixture", sql: sql)])
    try await database.vacuum(into: sealed)
    await database.close()
    return sealed
}

#if os(macOS) || os(Linux)
/// Whether the ThreadSanitizer runtime is loaded; its child processes abort at
/// launch, so exit tests run only in the unsanitized jobs.
private let threadSanitizerIsActive: Bool = {
    #if canImport(Darwin)
    let everywhere = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
    #else
    let everywhere: UnsafeMutableRawPointer? = nil  // RTLD_DEFAULT
    #endif
    return dlsym(everywhere, "__tsan_init") != nil
}()
#endif

private func refusal(_ sql: String, on source: SQLiteSource) async -> SQLiteError? {
    await caught { try await source.read { (tx) throws(SQLiteError) in try tx.queryRaw(sql, []) } }
}

@Suite("Source hardening", .tags(.source), .timeLimit(.minutes(2)))
struct SourceHardeningTests {
    // MARK: Table and function authority

    @Test("A declared scalar function never grants a table of the same name")
    func functionNameIsNoTable() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let sealed = try await sealedDatabase(directory, """
            CREATE TABLE authors (name TEXT);
            CREATE TABLE "length" (value TEXT);
            INSERT INTO authors VALUES ('Ada');
            INSERT INTO "length" VALUES ('secret');
            """)
        let source = try await openSource(sealed, .immutable) {
            $0.confinement.tables = .only(["authors"])
            $0.confinement.functions = ["length"]
        }
        let length = try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT length(name) FROM authors") }
        #expect(length == .integer(3))
        let table = await refusal(#"SELECT value FROM "length""#, on: source)
        #expect(code(table) == .notAuthorized)
        #expect(table?.reason?.contains("READ of table length") == true, "\(String(describing: table))")
        await source.close()
    }

    @Test("A table that shadows a declared table-valued function needs table authority")
    func shadowedTableFunction() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let sealed = try await sealedDatabase(directory, """
            CREATE TABLE authors (name TEXT);
            CREATE TABLE json_each (value TEXT);
            INSERT INTO json_each VALUES ('secret');
            """)
        let source = try await openSource(sealed, .immutable) { $0.confinement.tables = .only(["authors"]) }
        #expect(code(await refusal("SELECT value FROM json_each", on: source)) == .notAuthorized)
        await source.close()

        // Declared as a table, it is read.
        let permitted = try await openSource(sealed, .immutable) { $0.confinement.tables = .only(["authors", "json_each"]) }
        #expect(try await permitted.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT value FROM json_each") } == .text("secret"))
        await permitted.close()
    }

    @Test("A live source notices a shadowing table created after it opened")
    func shadowCreatedLater() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("live.sqlite")
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: [
            SQLiteMigration(version: 1, name: "authors", sql: #"CREATE TABLE authors (name TEXT, langs TEXT); INSERT INTO authors VALUES ('Ada', '["swift"]');"#)
        ])
        let source = try await openSource(path, .live) { $0.confinement.tables = .only(["authors"]) }
        let langs = try await source.read { (tx) throws(SQLiteError) in
            try tx.scalar("SELECT count(*) FROM authors, json_each(authors.langs)")
        }
        #expect(langs == .integer(1))
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("CREATE TABLE json_each (value TEXT)")
            try tx.execute("INSERT INTO json_each VALUES ('secret')")
        }
        #expect(code(await refusal("SELECT value FROM json_each", on: source)) == .notAuthorized)
        await source.close()
        await database.close()
    }

    // MARK: Byte-exact identity

    @Test("Canonically equivalent table names are distinct identifiers for the allowlist")
    func unicodeIdentifiers() async throws {
        #expect(composed == decomposed)  // Swift's equality …
        #expect(Array(composed.utf8) != Array(decomposed.utf8))  // … but different bytes.
        let directory = try SQLiteTemporaryDirectory()
        let sealed = try await sealedDatabase(directory, """
            CREATE TABLE "\(composed)" (v TEXT);
            CREATE TABLE "\(decomposed)" (v TEXT);
            INSERT INTO "\(composed)" VALUES ('composed');
            INSERT INTO "\(decomposed)" VALUES ('decomposed');
            """)
        // ASCII letters still ignore case, as in SQLite; the é must match by bytes.
        let source = try await openSource(sealed, .immutable) { $0.confinement.tables = .only(["CAF\u{E9}"]) }
        let value = try await source.read { (tx) throws(SQLiteError) in try tx.scalar(#"SELECT v FROM "\#(composed)""#) }
        #expect(value == .text("composed"))
        let other = await refusal(#"SELECT v FROM "\#(decomposed)""#, on: source)
        #expect(code(other) == .notAuthorized, "\(String(describing: other))")
        await source.close()

        // SQLite folds only ASCII: É (U+00C9) is not é.
        let upper = try await openSource(sealed, .immutable) { $0.confinement.tables = .only(["CAF\u{C9}"]) }
        #expect(code(await refusal(#"SELECT v FROM "\#(composed)""#, on: upper)) == .notAuthorized)
        await upper.close()
    }

    @Test("The statement cache keys SQL by its bytes, not by String equality")
    func cacheKeysAreBytes() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: directory.file("cache.sqlite")), migrations: [
            SQLiteMigration(version: 1, name: "fixture", sql: """
                CREATE TABLE "\(composed)" (v TEXT);
                CREATE TABLE "\(decomposed)" (v TEXT);
                INSERT INTO "\(composed)" VALUES ('composed');
                INSERT INTO "\(decomposed)" VALUES ('decomposed');
                """)
        ])
        let first = #"SELECT v FROM "\#(composed)""#
        let second = #"SELECT v FROM "\#(decomposed)""#
        #expect(first == second && Array(first.utf8) != Array(second.utf8))
        for _ in 0..<2 {  // the second round runs from the cache
            let values = try await database.read { (tx) throws(SQLiteError) in
                (try tx.queryRaw(first, []), try tx.queryRaw(second, []))
            }
            #expect(values.0.first?[0] == .text(Array("composed".utf8)))
            #expect(values.1.first?[0] == .text(Array("decomposed".utf8)))
        }
        await database.close()
    }

    @Test("Identifier keys fold ASCII case only and keep every other byte")
    func identifierKeys() {
        #expect(SQLiteIdentifierKey("Authors") == SQLiteIdentifierKey("aUTHORS"))
        #expect(SQLiteIdentifierKey(composed) != SQLiteIdentifierKey(decomposed))
        #expect(SQLiteIdentifierKey("caf\u{E9}") != SQLiteIdentifierKey("caf\u{C9}"))
        let tables = SQLiteConfinement.TableAuthority.only(["Authors"])
        #expect(tables.permits(SQLiteIdentifierKey("AUTHORS")))
        #expect(!tables.permits(SQLiteIdentifierKey("author")))
    }

    // MARK: Regular-file admission

    @Test("Directories are refused as not regular files in both modes")
    func directoryRefused() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let folder = directory.file("folder.sqlite")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        for mode in [SQLiteSourceMode.live, .immutable] {
            let error = await caught { try await openSource(folder, mode) }
            #expect(code(error) == .cantOpen)
            #expect(error?.description.contains("a directory") == true, "\(String(describing: error))")
        }
    }

    #if os(macOS) || os(Linux)  // exit tests need a child process
    /// Runs in a child process with an alarm: a FIFO without a writer would block a
    /// plain `open` forever, and the alarm turns that into a failed exit instead of
    /// a hung test run.
    @Test(
        "A FIFO without a writer is refused without blocking, in both modes",
        .disabled(if: threadSanitizerIsActive, "exit tests can't start a child process under ThreadSanitizer"))
    func fifoRefused() async {
        await #expect(processExitsWith: .success) {
            alarm(20)
            guard let directory = try? SQLiteTemporaryDirectory() else { exit(3) }
            let fifo = directory.file("pipe.sqlite")
            guard mkfifo(fifo, 0o600) == 0 else { exit(4) }
            for mode in [SQLiteSourceMode.live, .immutable] {
                let error = await caught { try await openSource(fifo, mode) }
                guard code(error) == .cantOpen, error?.description.contains("a FIFO") == true else { exit(1) }
            }
            exit(0)
        }
    }
    #endif

    // MARK: Limits on a source

    @Test("Row, byte, instruction and deadline limits stop a source read, and the source keeps working")
    func sourceLimits() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (_, sealed) = try await makeBlog(directory)
        let source = try await openSource(sealed, .immutable)
        let rows = await caught {
            try await source.read { (tx) throws(SQLiteError) in
                try tx.queryRaw("SELECT id FROM authors", [], limits: SQLiteQueryLimits(maxRows: 1))
            }
        }
        #expect(code(rows) == .rowLimitExceeded)
        let bytes = await caught {
            try await source.read { (tx) throws(SQLiteError) in
                try tx.queryRaw("SELECT profile FROM authors", [], limits: SQLiteQueryLimits(maxBytes: 16))
            }
        }
        #expect(code(bytes) == .resultTooLarge)
        let runaway = "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT count(*) FROM r"
        let instructions = await caught {
            try await source.read(limits: .init(timeout: .seconds(30), maxInstructions: 100_000)) { (tx) throws(SQLiteError) in
                try tx.scalar(runaway)
            }
        }
        #expect(code(instructions) == .instructionLimitExceeded)
        let deadline = await caught {
            try await source.read(limits: .init(timeout: .milliseconds(150), maxInstructions: Int.max)) { (tx) throws(SQLiteError) in
                try tx.scalar(runaway)
            }
        }
        #expect(code(deadline) == .deadlineExceeded)
        #expect(try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM tags") } == .integer(2))
        await source.close()
    }
}
