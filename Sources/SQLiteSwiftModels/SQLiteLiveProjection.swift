// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift

/// One result of a live projection and the store revision it was read at.
public struct SQLiteProjectionSnapshot<Value: Sendable & Equatable>: Sendable, Equatable {
    /// The store's ``SQLiteCommittedChange/sequence`` that the read saw: every batch
    /// up to it is included. It never decreases between results of one sequence.
    public let sequence: Int64
    /// The mapped result of the read.
    public let value: Value
}

extension SQLiteModelStore {
    /// The result of `read`, as an asynchronous sequence that follows the store's
    /// committed changes to `tables`.
    ///
    /// Use it for read-only projections of any shape: joins, aggregates, windows or
    /// search ranks. The caller declares the SQL, its mapping and the tables it reads;
    /// nothing is inferred from the SQL.
    ///
    /// ```swift
    /// let totals = store.projection(reading: ["authors", "notes"]) { tx throws(SQLiteError) in
    ///     try tx.query("""
    ///         SELECT a.name, count(n.id) FROM authors AS a LEFT JOIN notes AS n ON n.author_id = a.id
    ///         GROUP BY a.id ORDER BY a.name
    ///         """, limits: SQLiteQueryLimits(maxRows: 100))
    ///       .map { row throws(SQLiteError) in AuthorTotal(name: try row.text(0), notes: try row.integer(1)) }
    /// }
    /// for try await snapshot in totals { render(snapshot.value) }
    /// ```
    ///
    /// The first element is the current result. After that:
    ///
    /// - **Bounded.** Each committed batch that touches one of `tables` leads to at
    ///   most one new read, and a burst that arrives while the consumer is busy leads
    ///   to one read that includes all of it. Batches already in a read are skipped.
    /// - **Only real changes.** A result equal to the last one is not emitted.
    /// - **Self-healing.** After ``SQLiteChangeEvent/resyncRequired`` (a full buffer,
    ///   an unknown commit outcome or ``requestResync()``), the next element comes
    ///   from a fresh read with a new subscription.
    ///
    /// Only batches written through this store are seen. Writes with raw SQL, through
    /// another store or database instance, or by another process are not: call
    /// ``requestResync()`` after them. The sequence ends when the iterating task is
    /// cancelled or the store closes. One-shot reads stay available through
    /// `SQLiteDatabase.read`.
    ///
    /// - Parameters:
    ///   - tables: The tables whose changes make the result stale. A change to any
    ///     other table never causes a read.
    ///   - limits: Time and instruction bounds for each read. Row and byte limits
    ///     belong to the queries in `read`.
    ///   - bufferSize: How many undelivered change events the subscription holds
    ///     before it asks for a resync.
    ///   - read: Reads and maps the result, in one read transaction.
    public func projection<Value: Sendable & Equatable>(
        reading tables: Set<String>, limits: SQLiteOperationLimits? = nil, bufferSize: Int = 1024,
        _ read: @escaping @Sendable (SQLiteTransaction) throws(SQLiteError) -> Value
    ) -> SQLiteLiveProjection<Value> {
        SQLiteLiveProjection(store: self, tables: tables, limits: limits, bufferSize: bufferSize, read: read)
    }

    /// Tells every subscriber, live records and live projections included, that it
    /// may have missed a change, so each reads a fresh snapshot.
    ///
    /// Call it after writes the store can't see: raw SQL through the database,
    /// another store or database instance on the same file, another process, or
    /// applying a sync or restore. It publishes no batch and doesn't advance the
    /// store's sequence.
    public func requestResync() {
        hub.resyncAll()
    }
}

/// The asynchronous sequence ``SQLiteModelStore/projection(reading:limits:bufferSize:_:)``
/// returns. Each element is the full, current result.
public struct SQLiteLiveProjection<Value: Sendable & Equatable>: AsyncSequence, Sendable {
    /// Each element is the full, current result and the revision it was read at.
    public typealias Element = SQLiteProjectionSnapshot<Value>
    /// Iterating throws only `SQLiteError`.
    public typealias Failure = SQLiteError

    let store: SQLiteModelStore
    let tables: Set<String>
    let limits: SQLiteOperationLimits?
    let bufferSize: Int
    let read: @Sendable (SQLiteTransaction) throws(SQLiteError) -> Value

    /// Creates the iterator, which takes the first snapshot when it is first asked.
    public func makeAsyncIterator() -> Iterator {
        Iterator(sequence: self)
    }

    /// Iterate it from one task.
    public struct Iterator: AsyncIteratorProtocol {
        /// Each element is the full, current result and the revision it was read at.
        public typealias Element = SQLiteProjectionSnapshot<Value>
        /// Iterating throws only `SQLiteError`.
        public typealias Failure = SQLiteError

        private let sequence: SQLiteLiveProjection
        private var changes: SQLiteChangeSubscription?
        private var events: SQLiteChangeSubscription.Iterator?
        private var last: Element?
        private var finished = false
        /// How many reads ran, for tests.
        package private(set) var reads = 0
        /// How many subscriptions were opened (the first and one per resync), for tests.
        package private(set) var subscriptions = 0

        init(sequence: SQLiteLiveProjection) {
            self.sequence = sequence
        }

        /// The next result, or `nil` once the store closed or the task was cancelled.
        public mutating func next() async throws(SQLiteError) -> Element? {
            try await next(isolation: nil)
        }

        /// The next result, or `nil` once the store closed or the task was cancelled,
        /// without leaving the caller's isolation.
        public mutating func next(isolation actor: isolated (any Actor)?) async throws(SQLiteError) -> Element? {
            while !finished {
                if events == nil {
                    // Register, then read the snapshot and its sequence in one read.
                    let read = sequence.read, table = SQLiteModelSchema.sequenceTable
                    let (snapshot, subscription) = try await sequence.store.subscribe(
                        bufferSize: sequence.bufferSize, limits: sequence.limits
                    ) { (tx) throws(SQLiteError) -> Element in
                        try Self.snapshot(tx, table, read)
                    }
                    reads += 1
                    subscriptions += 1
                    changes = subscription
                    events = subscription.makeAsyncIterator()
                    if let element = emit(snapshot) { return element }
                    continue
                }
                guard let event = await events?.next(isolation: actor) else {
                    finished = true
                    changes = nil
                    return nil
                }
                switch event {
                case .resyncRequired:
                    changes = nil
                    events = nil
                case .committed(let change):
                    guard change.sequence > (last?.sequence ?? 0),
                          change.changes.contains(where: { sequence.tables.contains($0.table) })
                    else { continue }
                    let read = sequence.read, table = SQLiteModelSchema.sequenceTable
                    let snapshot = try await sequence.store.database.read(limits: sequence.limits) {
                        (tx) throws(SQLiteError) -> Element in
                        try Self.snapshot(tx, table, read)
                    }
                    reads += 1
                    if let element = emit(snapshot) { return element }
                }
            }
            return nil
        }

        /// Keeps the newest revision seen, and returns the snapshot if its value changed.
        private mutating func emit(_ snapshot: Element) -> Element? {
            defer {
                if snapshot.sequence >= (last?.sequence ?? 0) { last = snapshot }
            }
            guard let last else { return snapshot }
            guard snapshot.sequence >= last.sequence, snapshot.value != last.value else { return nil }
            return snapshot
        }

        private static func snapshot(
            _ tx: SQLiteTransaction, _ table: String,
            _ read: @Sendable (SQLiteTransaction) throws(SQLiteError) -> Value
        ) throws(SQLiteError) -> Element {
            let value = try read(tx)
            guard let row = try tx.queryOne("SELECT value FROM \(table) WHERE id = 1") else {
                throw .schemaMismatch(setting: table, expected: "one row", actual: "missing")
            }
            return SQLiteProjectionSnapshot(sequence: try row.integer(0), value: value)
        }
    }
}
