// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLiteSwift
import SQLiteSwiftTesting
import Testing

@Suite("Rollback-store profile", .tags(.durability), .timeLimit(.minutes(2)))
struct RollbackStoreTests {
    private func sidecars(_ path: String) -> [String] {
        ["-journal", "-wal", "-shm"].filter { FileManager.default.fileExists(atPath: path + $0) }
    }

    @Test("The profile applies and reads back DELETE, EXTRA and fullfsync, and leaves no sidecar files")
    func settings() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("store.sqlite")
        let configuration = SQLiteConfiguration.rollbackStore(path: path)
        #expect(configuration.readerCount == 0)
        let database = try await SQLiteDatabase.open(configuration, migrations: sampleMigrations)
        let settings = try await database.effectiveSettings()
        #expect(settings.journalMode == "delete")
        #expect(settings.synchronous == 3)
        #if canImport(Darwin)
        #expect(settings.fullFSync && settings.checkpointFullFSync)
        #endif
        try await database.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO items (name) VALUES ('a')") }
        #expect(sidecars(path).isEmpty)  // the journal exists only during a write
        let header = try headerBytes(path)
        #expect(header[18] == 1 && header[19] == 1)
        await database.close()

        let reopened = try await SQLiteDatabase.open(configuration, migrations: sampleMigrations)
        let count = try await reopened.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM items") }
        #expect(count == .integer(1))
        await reopened.close()
        #expect(sidecars(path).isEmpty, "\(sidecars(path))")
    }

    @Test("An existing WAL file is switched to rollback mode, not left in WAL")
    func switchesFromWAL() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("store.sqlite")
        let wal = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: sampleMigrations)
        try await wal.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO items (name) VALUES ('a')") }
        await wal.close()
        #expect(try headerBytes(path)[18] == 2)

        let store = try await SQLiteDatabase.open(.rollbackStore(path: path), migrations: sampleMigrations)
        #expect(try await store.effectiveSettings().journalMode == "delete")
        #expect(try await store.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM items") } == .integer(1))
        await store.close()
        #expect(try headerBytes(path)[18] == 1)
        // No WAL is left; Apple's SQLite may keep the old, unused -shm file.
        #expect(sidecars(path).filter { $0 != "-shm" }.isEmpty, "\(sidecars(path))")
    }

    @Test("Rollback mode with reader connections is refused")
    func refusesReaders() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteConfiguration.rollbackStore(path: directory.file("store.sqlite"))
        configuration.readerCount = 2
        let error = await caught { try await SQLiteDatabase.open(configuration, migrations: sampleMigrations) }
        #expect(code(error) == .invalidConfiguration)
        // In memory, the journal mode doesn't apply.
        var memory = SQLiteConfiguration.inMemory()
        memory.journalMode = .delete
        let database = try await SQLiteDatabase.open(memory, migrations: sampleMigrations)
        #expect(try await database.effectiveSettings().journalMode == "memory")
        await database.close()
    }

    @Test("An unknown commit outcome resolves on a fresh connection, and reopening keeps exactly the durable rows")
    func commitFaultAndReopen() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("store.sqlite")
        let database = try await SQLiteDatabase.open(.rollbackStore(path: path), migrations: sampleMigrations)
        try await database.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO items (name) VALUES ('durable')") }
        try await database.injectFault(.commitOutcomeUnknown)
        let outcome = await database.writeReportingOutcome { (tx) throws(SQLiteError) in
            try tx.execute("INSERT INTO items (name) VALUES ('maybe')")
        }
        guard case .unknown = outcome else { Issue.record("got \(outcome)"); return }
        let durable = try await database.resolveCommit { (tx) throws(SQLiteError) in
            try tx.queryOne("SELECT 1 FROM items WHERE name = 'maybe'") != nil
        }
        #expect(!durable)
        await database.close()
        #expect(sidecars(path).isEmpty, "\(sidecars(path))")

        let reopened = try await SQLiteDatabase.open(.rollbackStore(path: path), migrations: sampleMigrations)
        let rows = try await reopened.read { (tx) throws(SQLiteError) in
            try tx.query("SELECT name FROM items ORDER BY id")
        }
        #expect(try rows.map { try $0.text(0) } == ["durable"])
        #expect(try await reopened.integrityCheck().isIntact)
        await reopened.close()
    }

    @Test("A crash during a write leaves a hot journal that the next open rolls back")
    func hotJournalRecovery() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("store.sqlite")
        let crashed = directory.file("crashed.sqlite")
        var configuration = SQLiteConfiguration.rollbackStore(path: path)
        configuration.limits.statementCacheCapacity = 0
        let database = try await SQLiteDatabase.open(configuration, migrations: sampleMigrations)
        try await database.write { (tx) throws(SQLiteError) in
            for index in 0..<200 { try tx.execute("INSERT INTO items (name, payload) VALUES (?, zeroblob(2000))", [.text("old\(index)")]) }
        }
        let latch = SQLiteTestLatch()
        let writing = Task {
            try await database.write { (tx) throws(SQLiteError) in
                // Enough changed pages that SQLite spills some into the file before COMMIT.
                try tx.execute("PRAGMA cache_size = 2")
                try tx.execute("UPDATE items SET name = 'new' || id, payload = zeroblob(3000)")
                latch.blockingWait()
            }
        }
        #expect(await latch.waitUntilEntered())
        // The files as a crash would leave them: database plus its journal.
        let manager = FileManager.default
        #expect(manager.fileExists(atPath: path + "-journal"))
        try manager.copyItem(atPath: path, toPath: crashed)
        try manager.copyItem(atPath: path + "-journal", toPath: crashed + "-journal")
        latch.open()
        try await writing.value
        await database.close()

        let recovered = try await SQLiteDatabase.open(.rollbackStore(path: crashed), migrations: sampleMigrations)
        let (old, new) = try await recovered.read { (tx) throws(SQLiteError) in
            (try tx.scalar("SELECT count(*) FROM items WHERE name LIKE 'old%'"),
             try tx.scalar("SELECT count(*) FROM items WHERE name LIKE 'new%'"))
        }
        #expect(old == .integer(200) && new == .integer(0))
        #expect(try await recovered.integrityCheck().isIntact)
        // The rolled-back journal may stay (zeroed) until the next write deletes it.
        try await recovered.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO items (name) VALUES ('after')") }
        await recovered.close()
        #expect(sidecars(crashed).isEmpty, "\(sidecars(crashed))")
    }

    @Test("A rollback store seals into a file an immutable source reads")
    func sealsForSource() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("staging.sqlite")
        let sealed = directory.file("artifact.sqlite")
        let store = try await SQLiteDatabase.open(.rollbackStore(path: path), migrations: blogMigrations)
        try await store.vacuum(into: sealed)
        await store.close()
        let source = try await openSource(sealed, .immutable)
        let tags = try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM tags") }
        #expect(tags == .integer(2))
        await source.close()
    }
}
