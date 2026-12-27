// SPDX-License-Identifier: Apache-2.0

@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing
#if IsolatedEngine
import CSQLiteSwiftIsolated
#elseif os(Linux)
import CSQLiteSwift
#else
import SQLite3
#endif

@Suite("Transaction cleanup under cancellation", .tags(.concurrency), .timeLimit(.minutes(1)))
struct FinishingTests {
    @Test("Cancellation during ROLLBACK leaves the writer reusable", arguments: [false, true])
    func rollbackDuringCancellation(explicit: Bool) async throws {
        let entered = SQLiteTestLatch()
        // The trace context must outlive the connection, including on test failure.
        defer { withExtendedLifetime(entered) {} }
        try await withDatabase { database, _ in
            let writing = Task {
                try await database.writeOrRollback { tx throws(SQLiteError) -> SQLiteTransactionOutcome<Void> in
                    try tx.execute("INSERT INTO items (name) VALUES ('discard')")
                    // Pause inside SQLite, after cleanup has started but before the rollback opcode.
                    let db = try tx.connectionHandle()
                    let context = Unmanaged.passUnretained(entered).toOpaque()
                    sqlite3_trace_v2(db, UInt32(SQLITE_TRACE_STMT), { _, raw, _, sql in
                        if let raw, let sql, String(cString: sql.assumingMemoryBound(to: CChar.self)) == "ROLLBACK" {
                            Unmanaged<SQLiteTestLatch>.fromOpaque(raw).takeUnretainedValue().blockingWait()
                        }
                        return 0
                    }, context)
                    if explicit { return .rollback(()) }
                    // Model the two halves of onCancel: the worker observes the
                    // latched token before the handler gets the interrupt lock.
                    tx.core.activeToken?.cancel()
                    return .commit(())
                }
            }
            let reachedRollback = await entered.waitUntilEntered()
            writing.cancel()
            entered.open()
            let result = await writing.result
            try #require(reachedRollback)
            if explicit {
                try result.get()
            } else if case .failure(let error) = result {
                #expect((error as? SQLiteError)?.code == .interrupted)
            } else {
                Issue.record("The original error was lost")
            }
            let clean = try await database.writer.run { core throws(SQLiteError) in
                sqlite3_trace_v2(try core.handle(), 0, nil, nil)
                return core.isAutocommit
            }
            #expect(clean)
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("INSERT INTO items (name) VALUES ('kept')")
            }
            let names = try await database.read { tx throws(SQLiteError) in
                try tx.scalar("SELECT group_concat(name) FROM items")
            }
            #expect(names == .text("kept"))
        }
    }
}
