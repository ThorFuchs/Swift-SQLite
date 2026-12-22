// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import SQLiteSwift
@testable import SQLiteSwiftModels
import SQLiteSwiftTesting
import Testing

/// One row of the join-and-aggregate projection: each article with the readings that
/// point at it (`readings.note = articles.id`).
private struct Tally: Sendable, Equatable {
    var title: String
    var readings: Int64
    var total: Double
}

private let tallySQL = """
    SELECT a.title, count(r.id), total(r.value)
    FROM articles AS a LEFT JOIN readings AS r ON r.note = a.id
    GROUP BY a.id ORDER BY a.title
    """

private func tallies(limits: SQLiteQueryLimits? = nil) -> @Sendable (SQLiteTransaction) throws(SQLiteError) -> [Tally] {
    { (tx) throws(SQLiteError) in
        try tx.query(tallySQL, limits: limits).map { (row) throws(SQLiteError) in
            Tally(title: try row.text(0), readings: try row.integer(1), total: try row.real(2))
        }
    }
}

@Suite("O1: observed read projections (no main actor)", .timeLimit(.minutes(2)))
struct LiveProjectionTests {
    let article = Article(id: "a1", title: "Alpha", summary: nil, featured: false, status: .draft)
    let reading = Reading(id: 1, value: 2.5, takenAt: Date(timeIntervalSince1970: 1_700_000_000), count: 0, note: "a1")

    private func withStore<T>(_ body: (SQLiteModelStore) async throws -> T) async throws -> T {
        try await withRecordDatabase { database in try await body(SQLiteModelStore(database: database)) }
    }

    private func tallyProjection(_ store: SQLiteModelStore, bufferSize: Int = 1024) -> SQLiteLiveProjection<[Tally]> {
        store.projection(reading: ["articles", "readings"], bufferSize: bufferSize, tallies())
    }

    @Test("The current result first, then a new result for a write to either side of the join")
    func followsBothSides() async throws {
        try await withStore { store in
            var live = tallyProjection(store).makeAsyncIterator()
            let empty = try #require(try await live.next())
            #expect(empty.value.isEmpty && empty.sequence == 0)

            try await store.writeRecords([.insert(article)])                       // left side
            let one = try #require(try await live.next())
            #expect(one.value == [Tally(title: "Alpha", readings: 0, total: 0)] && one.sequence == 1)

            try await store.writeRecords([.insert(reading)])                       // right side
            let two = try #require(try await live.next())
            #expect(two.value == [Tally(title: "Alpha", readings: 1, total: 2.5)] && two.sequence == 2)

            let r2 = changed(reading) { $0.id = 2; $0.value = 1.5 }
            try await store.writeRecords([.insert(r2)])                            // the aggregate changes
            #expect(try await live.next()?.value == [Tally(title: "Alpha", readings: 2, total: 4)])
            #expect(live.reads == 4)
        }
    }

    @Test("Writes to undeclared tables never read; writes that leave the result equal never emit")
    func unrelatedAndEqual() async throws {
        try await withStore { store in
            try await store.writeRecords([.insert(article)])
            var live = tallyProjection(store).makeAsyncIterator()
            #expect(try await live.next()?.value.count == 1)

            let attachment = Attachment(
                id: UUID(), name: "n", bytes: [1], price: nil, owner: UUID(),
                created: SQLiteTimestamp(millisecondsSince1970: 0))
            try await store.writeRecords([.insert(attachment)])                    // undeclared table: no read
            let stray = changed(reading) { $0.id = 50; $0.note = "nobody" }
            try await store.writeRecords([.insert(stray)])                         // declared, but same result: read, no emit
            try await store.writeRecords([.insert(reading)])                       // a real change

            let next = try #require(try await live.next())
            #expect(next.value == [Tally(title: "Alpha", readings: 1, total: 2.5)])
            #expect(next.sequence == 4)
            #expect(live.reads == 2)                                               // snapshot, then one read for both

        }
    }

    @Test("A burst while the consumer is busy becomes one read, and the sequence never goes back")
    func coalesces() async throws {
        try await withStore { store in
            try await store.writeRecords([.insert(article)])
            var live = tallyProjection(store).makeAsyncIterator()
            _ = try await live.next()
            for id in 1...20 { try await store.writeRecords([.insert(changed(reading) { $0.id = Int64(id) })]) }
            let burst = try #require(try await live.next())
            #expect(burst.value[0].readings == 20 && burst.sequence == 21)
            #expect(live.reads == 2)                                               // all twenty at once
            try await store.writeRecords([.insert(changed(reading) { $0.id = 21 })])
            let after = try #require(try await live.next())
            #expect(after.value[0].readings == 21 && after.sequence == 22)
        }
    }

    @Test("A full buffer leads to a fresh read with a new subscription, then live again")
    func overflowRereads() async throws {
        try await withStore { store in
            try await store.writeRecords([.insert(article)])
            var live = tallyProjection(store, bufferSize: 2).makeAsyncIterator()
            _ = try await live.next()
            for id in 1...10 { try await store.writeRecords([.insert(changed(reading) { $0.id = Int64(id) })]) }
            #expect(try await live.next()?.value[0].readings == 10)
            try await store.writeRecords([.insert(changed(reading) { $0.id = 11 })])
            #expect(try await live.next()?.value[0].readings == 11)
            #expect(store.hub.subscriberCount == 1)                                // the old one is gone
        }
    }

    @Test("A rolled-back write publishes nothing and causes no read")
    func rollbackIsInvisible() async throws {
        try await withStore { store in
            guard case .committed(let reports) = try await store.writeRecords([.insert(article)]) else {
                Issue.record("insert"); return
            }
            let version = try #require(reports[0].outcome(as: Article.self)?.snapshot).version
            var live = tallyProjection(store).makeAsyncIterator()
            _ = try await live.next()

            // The first write is accepted, the second is stale: the whole batch rolls back.
            let renamed = changed(article) { $0.title = "Renamed" }
            let stale = try SQLiteRecordVersion(revision: version.revision + 5, incarnation: version.incarnation)
            let result = try await store.writeRecords([.insert(reading), .update(renamed, expecting: stale)])
            guard case .rolledBack = result else { Issue.record("got \(result)"); return }

            try await store.writeRecords([.insert(changed(reading) { $0.id = 9 })])
            let next = try #require(try await live.next())
            #expect(next.value == [Tally(title: "Alpha", readings: 1, total: 2.5)])
            #expect(next.sequence == 2)                                            // no sequence was used up
            #expect(live.reads == 2)
        }
    }

    @Test("An unknown commit outcome leads to a fresh read of what the database holds")
    func unknownOutcomeRereads() async throws {
        try await withStore { store in
            try await store.writeRecords([.insert(article)])
            var live = tallyProjection(store).makeAsyncIterator()
            _ = try await live.next()

            let r = reading
            let error = await caught {
                try await store.managedWrite(origin: nil) { (tx) throws(SQLiteError) in
                    let report = try SQLiteRecordWrite.insert(r).run(at: 0, in: tx)
                    tx.core.failNextCommitForTesting = true
                    return .commit(((), [report]))
                }
            }
            #expect(error?.code == .commitOutcomeUnknown)
            // The injected failure rolled the batch back, so the fresh read equals the
            // last result and isn't emitted; the next real change is.
            try await store.writeRecords([.insert(changed(reading) { $0.id = 2 })])
            let next = try #require(try await live.next())
            #expect(next.value == [Tally(title: "Alpha", readings: 1, total: 2.5)])
            #expect(next.value == (try await store.database.read(tallies())))
            #expect(live.subscriptions == 2)                                       // resubscribed after the resync
        }
    }

    @Test("Raw SQL writes stay invisible until requestResync()")
    func rawWritesNeedResync() async throws {
        try await withStore { store in
            try await store.writeRecords([.insert(article)])
            var live = tallyProjection(store).makeAsyncIterator()
            let first = try #require(try await live.next())

            let r = reading
            try await store.database.write { (tx) throws(SQLiteError) in try insertRaw(r, in: tx) }
            #expect(live.reads == 1)                                               // the store saw nothing
            store.requestResync()
            let next = try #require(try await live.next())
            #expect(next.value == [Tally(title: "Alpha", readings: 1, total: 2.5)])
            #expect(next.sequence == first.sequence)                               // no batch was published
        }
    }

    @Test("A second database on the same file is invisible until requestResync()")
    func secondInstanceNeedsResync() async throws {
        try await withTwoRecordDatabases { first, second in
            let store = SQLiteModelStore(database: first)
            let other = SQLiteModelStore(database: second)
            try await store.writeRecords([.insert(article)])
            var live = tallyProjection(store).makeAsyncIterator()
            _ = try await live.next()

            try await other.writeRecords([.insert(reading)])                       // another store's hub
            #expect(live.reads == 1)
            store.requestResync()
            #expect(try await live.next()?.value == [Tally(title: "Alpha", readings: 1, total: 2.5)])
        }
    }

    @Test("Results keep pace with concurrent writers: values only grow and sequences never go back", arguments: 0..<3)
    func concurrentWriters(round: Int) async throws {
        try await withStore { store in
            try await store.writeRecords([.insert(article)])
            let updates = 40
            let r = reading
            let writer = Task {
                for id in 1...updates {
                    try await store.writeRecords([.insert(changed(r) { $0.id = Int64(id) })])
                }
            }
            var lastCount: Int64 = -1, lastSequence: Int64 = -1
            for try await snapshot in tallyProjection(store) {
                let count = snapshot.value[0].readings
                #expect(count > lastCount && snapshot.sequence > lastSequence)
                #expect(snapshot.sequence == count + 1)                            // one batch per reading
                (lastCount, lastSequence) = (count, snapshot.sequence)
                if count == Int64(updates) { break }
            }
            try await writer.value
            #expect(lastCount == Int64(updates))
        }
    }

    @Test("Each read is bounded: a row limit throws instead of truncating, an instruction budget interrupts")
    func limits() async throws {
        try await withStore { store in
            try await store.writeRecords([
                .insert(article), .insert(changed(article) { $0.id = "a2"; $0.title = "Beta" }),
            ])
            var rows = store.projection(reading: ["articles"], tallies(limits: SQLiteQueryLimits(maxRows: 1)))
                .makeAsyncIterator()
            #expect(await caught { try await rows.next() }?.code == .rowLimitExceeded)

            let budget = store.projection(reading: ["articles"], limits: SQLiteOperationLimits(maxInstructions: 10_000)) {
                (tx) throws(SQLiteError) in
                try tx.scalar("WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 1000000) SELECT count(*) FROM c")
            }
            var interrupted = budget.makeAsyncIterator()
            #expect(await caught { try await interrupted.next() }?.code == .instructionLimitExceeded)
            #expect(store.hub.subscriberCount == 0)                                // nothing left registered
        }
    }

    @Test("It ends when the consumer is cancelled or the store closes")
    func endsCleanly() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("projection.sqlite")), migrations: recordMigrations)
        let store = SQLiteModelStore(database: database)

        let first = Signal()
        let projection = tallyProjection(store)
        let consumer = Task { () -> Int in
            var seen = 0
            for try await _ in projection {
                seen += 1
                first.fire()
            }
            return seen
        }
        await first.next()
        consumer.cancel()
        #expect(try await consumer.value == 1)
        #expect(store.hub.subscriberCount == 0)

        var live = tallyProjection(store).makeAsyncIterator()
        _ = try await live.next()
        await store.close()
        #expect(try await live.next() == nil)
    }
}
