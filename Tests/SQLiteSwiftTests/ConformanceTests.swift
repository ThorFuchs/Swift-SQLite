// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// Runs the generic conformance kit against several configurations.
@Suite("Conformance kit", .tags(.conformance), .timeLimit(.minutes(2)))
struct ConformanceTests {
    static let checks = SQLiteConformanceKit.Check.allCases

    private func expectPassed(_ result: SQLiteConformanceKit.CheckResult) {
        #expect(result.outcome == .passed, "\(result.check): \(result.outcome) notes: \(result.notes)")
    }

    @Test("Default pool (1 writer + 4 readers), synchronous=FULL", arguments: checks)
    func defaultConfiguration(check: SQLiteConformanceKit.Check) async {
        let kit = SQLiteConformanceKit(migrations: sampleMigrations)
        expectPassed(await kit.run(check))
    }

    @Test("Single connection", arguments: checks)
    func singleConnection(check: SQLiteConformanceKit.Check) async {
        let kit = SQLiteConformanceKit(migrations: sampleMigrations) { path in
            SQLiteConfiguration.singleConnection(path: path)
        }
        expectPassed(await kit.run(check))
    }

    @Test("synchronous=NORMAL opt-in, fullfsync off, 2 readers, no statement cache", arguments: checks)
    func normalSynchronous(check: SQLiteConformanceKit.Check) async {
        let kit = SQLiteConformanceKit(migrations: sampleMigrations) { path in
            var configuration = SQLiteConfiguration(path: path)
            configuration.synchronous = .normal
            configuration.appleFullFSync = false
            configuration.readerCount = 2
            configuration.limits.statementCacheCapacity = 0
            return configuration
        }
        expectPassed(await kit.run(check))
    }

    @Test("synchronous=EXTRA with a file identity", arguments: checks)
    func extraSynchronous(check: SQLiteConformanceKit.Check) async {
        let kit = SQLiteConformanceKit(migrations: sampleMigrations) { path in
            var configuration = SQLiteConfiguration(path: path)
            configuration.synchronous = .extra
            configuration.fileIdentity = SQLiteFileIdentity(applicationID: 0x5445_5354, pageSize: 16384)
            return configuration
        }
        expectPassed(await kit.run(check))
    }

    @Test("No consumer migrations", arguments: checks)
    func noMigrations(check: SQLiteConformanceKit.Check) async {
        let kit = SQLiteConformanceKit()
        expectPassed(await kit.run(check))
    }

    @Test("In-memory database skips file-only checks", arguments: checks)
    func inMemory(check: SQLiteConformanceKit.Check) async {
        let kit = SQLiteConformanceKit(migrations: sampleMigrations) { _ in .inMemory() }
        let result = await kit.run(check)
        switch check {
        case .schemaTooNew, .busyContention, .walCheckpoint, .recoveryAfterAbortedWrite:
            #expect(result.outcome == .skipped("needs a file database"))
        default:
            expectPassed(result)
        }
    }

    @Test("Checks that need foreign keys are skipped when they are off")
    func foreignKeysOff() async {
        let kit = SQLiteConformanceKit(migrations: sampleMigrations) { path in
            var configuration = SQLiteConfiguration(path: path)
            configuration.foreignKeys = false
            return configuration
        }
        #expect(await kit.run(.commitFailure).outcome == .skipped("needs foreignKeys enabled"))
        expectPassed(await kit.run(.compareAndSetConflict))
    }

    @Test("runAll returns every check in order")
    func runAll() async {
        let results = await SQLiteConformanceKit(migrations: sampleMigrations).runAll()
        #expect(results.map(\.check) == SQLiteConformanceKit.Check.allCases)
        #expect(results.count == 13)
        #expect(SQLiteConformanceKit.Check.fileIdentity.name == "fileIdentity")
        for result in results { expectPassed(result) }
    }

    @Test("A setup that breaks the kit's probe table is reported as failed, with a reason")
    func brokenSetupFails() async {
        // A consumer table with the probe's name that refuses every row.
        let hostile = sampleMigrations + [SQLiteMigration(version: 4, name: "hostile", sql: """
            CREATE TABLE sqliteswift_probe (id INTEGER PRIMARY KEY, version INTEGER NOT NULL DEFAULT 1,
                                            payload BLOB, CHECK (0));
            """)]
        let result = await SQLiteConformanceKit(migrations: hostile).run(.compareAndSetConflict)
        guard case .failed(let reason) = result.outcome else {
            Issue.record("expected a failure, got \(result.outcome)")
            return
        }
        #expect(!reason.isEmpty)
    }
}
