// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// The examples of the "Testing your store" article, run as written.
@Suite("Testing your store (article)", .tags(.documentation), .timeLimit(.minutes(2)))
struct TestingArticleTests {
    @Test("An injected unknown commit outcome leaves nothing durable, and resolveCommit says so")
    func unknownCommitOutcome() async throws {
        try await withDatabase { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("CREATE TABLE inputs (key TEXT PRIMARY KEY)")
            }
            let key = "input-1"
            try await database.injectFault(.commitOutcomeUnknown)
            let outcome = await database.writeReportingOutcome { (tx) throws(SQLiteError) in
                try tx.execute("INSERT INTO inputs (key) VALUES (?)", [.text(key)])
            }
            guard case .unknown = outcome else { Issue.record("expected an unknown outcome"); return }
            let stored = try await database.resolveCommit { (tx) throws(SQLiteError) in
                try tx.queryOne("SELECT 1 FROM inputs WHERE key = ?", [.text(key)]) != nil
            }
            #expect(!stored)
        }
    }

    @Test("A latch holds the write lock at a known point, with bounded waits on both sides")
    func latchHoldsTheWriteLock() async throws {
        try await withDatabase { database, _ in
            let latch = SQLiteTestLatch()
            let holder = Task {
                try await database.write { (_) throws(SQLiteError) in _ = latch.blockingWait() }
            }
            #expect(await latch.waitUntilEntered())
            #expect(latch.hasEntered && !latch.isOpen)
            latch.open()
            try await holder.value
            #expect(latch.isOpen)
        }
    }

    @Test("A manual clock moves only when told to")
    func manualClock() {
        let clock = SQLiteManualClock(SQLiteTimestamp(millisecondsSince1970: 0))
        #expect(clock.now().millisecondsSince1970 == 0)
        clock.advance(by: .seconds(2))
        #expect(clock.now().millisecondsSince1970 == 2_000)
        clock.set(SQLiteTimestamp(millisecondsSince1970: 5))
        #expect(clock.now().millisecondsSince1970 == 5)
    }

    @Test("A temporary directory is removed when asked, and removing twice is safe")
    func temporaryDirectory() throws {
        let directory = try SQLiteTemporaryDirectory(prefix: "article")
        #expect(FileManager.default.fileExists(atPath: directory.path))
        directory.remove()
        directory.remove()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
