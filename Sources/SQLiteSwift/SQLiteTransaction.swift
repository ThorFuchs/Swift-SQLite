// SPDX-License-Identifier: Apache-2.0

#if IsolatedEngine
internal import CSQLiteSwiftIsolated
#elseif os(Linux)
internal import CSQLiteSwift
#else
internal import SQLite3
#endif

/// An open transaction, passed to the closures of ``SQLiteDatabase/read(limits:_:)`` and
/// ``SQLiteDatabase/write(limits:_:)``.
///
/// A transaction is valid only inside its closure and only on the thread that calls
/// the closure; it isn't `Sendable`. Using it afterwards throws
/// ``SQLiteError/Code/misuse``. Transaction control statements (`BEGIN`, `COMMIT`,
/// `ROLLBACK`) are refused; SQLiteSwift owns the transaction. `SAVEPOINT` is allowed.
public final class SQLiteTransaction {
    /// Whether a transaction may write.
    public enum Kind: Sendable, Hashable {
        /// A deferred read transaction: one WAL snapshot for the whole closure.
        case read
        /// A `BEGIN IMMEDIATE` write transaction on the single writer connection.
        case write
    }

    /// Whether this is a read or a write transaction.
    public let kind: Kind
    let core: SQLiteConnectionCore
    private var isValid = true

    init(core: SQLiteConnectionCore, kind: Kind) {
        self.core = core
        self.kind = kind
    }

    func invalidate() { isValid = false }

    /// The clock from ``SQLiteConfiguration/clock``.
    public var clock: any SQLiteClock { core.configuration.clock }

    /// The configured limits.
    public var limits: SQLiteLimits { core.configuration.limits }

    private func ensureUsable() throws(SQLiteError) {
        guard isValid else {
            throw .misuse("a transaction was used after its closure returned")
        }
        try core.checkStop()
    }

    private func checkWritable(_ statement: OpaquePointer) throws(SQLiteError) {
        if kind == .read, sqlite3_stmt_readonly(statement) == 0 {
            throw .readOnly("a read transaction cannot run statements that write")
        }
    }

    private func resolve(_ limits: SQLiteQueryLimits?) throws(SQLiteError) -> (rows: Int, bytes: Int) {
        let configured = core.configuration.limits
        let rows = limits?.maxRows ?? configured.defaultMaxRows
        let bytes = limits?.maxBytes ?? configured.defaultMaxResultBytes
        guard rows > 0 else { throw .invalidArgument("maxRows must be positive") }
        guard bytes > 0, bytes <= configured.hardMaxResultBytes else {
            throw .invalidArgument("maxBytes must be in 1...\(configured.hardMaxResultBytes) (the hard cap)")
        }
        return (rows, bytes)
    }

    // MARK: Statements

    /// Runs one statement that returns no rows of interest.
    ///
    /// - Parameters:
    ///   - sql: Exactly one SQL statement. Use `?` placeholders for values.
    ///   - bindings: One value per placeholder, in order.
    /// - Returns: The rows changed and the last inserted rowid.
    /// - Throws: ``SQLiteError/Code/invalidArgument`` for SQL with more than one
    ///   statement or a wrong number of bindings, ``SQLiteError/Code/misuse`` after the
    ///   transaction's closure returned, and SQLite's errors, such as
    ///   ``SQLiteError/Code/constraint``.
    @discardableResult
    public func execute(_ sql: String, _ bindings: [SQLiteValue] = []) throws(SQLiteError) -> SQLiteChanges {
        try ensureUsable()
        let (statement, isCached) = try core.prepare(sql, cached: true)
        defer { core.release(statement, isCached: isCached) }
        try checkWritable(statement)
        try core.bind(bindings, to: statement)
        return try stepToCompletion(statement)
    }

    private func stepToCompletion(_ statement: OpaquePointer) throws(SQLiteError) -> SQLiteChanges {
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw core.error(rc) }
            try core.checkStop()
        }
        let db = try core.handle()
        return SQLiteChanges(
            changedRows: Int(sqlite3_changes64(db)),
            lastInsertRowID: sqlite3_last_insert_rowid(db))
    }

    /// Runs several `;`-separated statements without bindings (for example a
    /// migration script). Statements aren't cached.
    public func executeScript(_ sql: String) throws(SQLiteError) {
        try ensureUsable()
        let db = try core.handle()
        var failure: SQLiteError?
        sql.withCString { start in
            var cursor: UnsafePointer<CChar>? = start
            while let current = cursor, current.pointee != 0 {
                var statement: OpaquePointer?
                var tail: UnsafePointer<CChar>?
                let rc = sqlite3_prepare_v2(db, current, -1, &statement, &tail)
                guard rc == SQLITE_OK else { failure = core.error(rc); return }
                cursor = tail
                guard let statement else { continue }  // whitespace or comment
                defer { sqlite3_finalize(statement) }
                if kind == .read, sqlite3_stmt_readonly(statement) == 0 {
                    failure = .readOnly("a read transaction cannot run statements that write")
                    return
                }
                while true {
                    if let stop = core.pendingStop() { failure = stop; return }
                    let step = sqlite3_step(statement)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW else { failure = core.error(step); return }
                }
            }
        }
        if let failure { throw failure }
    }

    /// Runs a query and returns all rows, within row and byte limits.
    ///
    /// More rows than the row limit throw ``SQLiteError/Code/rowLimitExceeded``;
    /// more bytes than the byte budget throw ``SQLiteError/Code/resultTooLarge``.
    /// Results are never silently truncated.
    ///
    /// - Parameters:
    ///   - sql: Exactly one SQL statement. Use `?` placeholders for values.
    ///   - bindings: One value per placeholder, in order.
    ///   - limits: Row and byte limits, or `nil` for the configured defaults.
    /// - Returns: Every row of the result.
    /// - Throws: ``SQLiteError/Code/rowLimitExceeded``, ``SQLiteError/Code/resultTooLarge``,
    ///   and the errors of ``execute(_:_:)``.
    public func query(
        _ sql: String, _ bindings: [SQLiteValue] = [], limits: SQLiteQueryLimits? = nil
    ) throws(SQLiteError) -> [SQLiteRow] {
        try ensureUsable()
        let (maxRows, maxBytes) = try resolve(limits)
        let (statement, isCached) = try core.prepare(sql, cached: true)
        defer { core.release(statement, isCached: isCached) }
        try checkWritable(statement)
        try core.bind(bindings, to: statement)
        return try core.collectRows(statement, maxRows: maxRows, maxBytes: maxBytes)
    }

    /// Runs one statement with raw bindings, which keep exact TEXT bytes (including
    /// invalid UTF-8 and embedded NUL).
    @discardableResult
    public func executeRaw(_ sql: String, _ bindings: [SQLiteRawValue]) throws(SQLiteError) -> SQLiteChanges {
        try ensureUsable()
        let (statement, isCached) = try core.prepare(sql, cached: true)
        defer { core.release(statement, isCached: isCached) }
        try checkWritable(statement)
        try core.bind(bindings, to: statement)
        return try stepToCompletion(statement)
    }

    /// Runs a query and returns rows with the exact stored bytes, within row and byte
    /// limits.
    ///
    /// TEXT comes back as ``SQLiteRawValue/text(_:)`` bytes, exactly as stored,
    /// including invalid UTF-8 and embedded NUL bytes; nothing is decoded or repaired.
    /// Limits work as in ``query(_:_:limits:)``.
    ///
    /// - Parameters:
    ///   - sql: Exactly one SQL statement. Use `?` placeholders for values.
    ///   - bindings: One value per placeholder, in order, bound byte for byte.
    ///   - limits: Row and byte limits, or `nil` for the configured defaults.
    /// - Returns: Every row of the result, with the stored bytes.
    /// - Throws: As ``query(_:_:limits:)``.
    public func queryRaw(
        _ sql: String, _ bindings: [SQLiteRawValue] = [], limits: SQLiteQueryLimits? = nil
    ) throws(SQLiteError) -> [SQLiteRawRow] {
        try ensureUsable()
        let (maxRows, maxBytes) = try resolve(limits)
        let (statement, isCached) = try core.prepare(sql, cached: true)
        defer { core.release(statement, isCached: isCached) }
        try checkWritable(statement)
        try core.bind(bindings, to: statement)
        return try core.collectRawRows(statement, maxRows: maxRows, maxBytes: maxBytes)
    }

    /// Runs a query expected to return at most one row.
    public func queryOne(
        _ sql: String, _ bindings: [SQLiteValue] = [], maxBytes: Int? = nil
    ) throws(SQLiteError) -> SQLiteRow? {
        try query(sql, bindings, limits: SQLiteQueryLimits(maxRows: 1, maxBytes: maxBytes)).first
    }

    /// Runs a query and returns the first column of the first row, or `nil` if there
    /// is no row.
    ///
    /// - Parameters:
    ///   - sql: Exactly one SQL statement. Use `?` placeholders for values.
    ///   - bindings: One value per placeholder, in order.
    /// - Throws: As ``query(_:_:limits:)``.
    public func scalar(_ sql: String, _ bindings: [SQLiteValue] = []) throws(SQLiteError) -> SQLiteValue? {
        try queryOne(sql, bindings)?.values.first
    }

    // MARK: Bounded BLOB reads

    /// Reads one BLOB (or text) column, checking its size with `length(column)` before
    /// loading it.
    ///
    /// The size check runs as its own query, so SQLite never loads an oversized value
    /// into memory. Both queries run in this transaction's snapshot.
    ///
    /// - Returns: The bytes, or `nil` if no row matches or the column is NULL.
    /// - Throws: ``SQLiteError/Code/resultTooLarge`` if the value is larger than
    ///   `maxBytes` (default: ``SQLiteLimits/defaultMaxResultBytes``).
    public func readBlob(
        table: SQLiteIdentifier,
        column: SQLiteIdentifier,
        keyColumn: SQLiteIdentifier,
        key: SQLiteValue,
        maxBytes: Int? = nil
    ) throws(SQLiteError) -> [UInt8]? {
        let (_, limit) = try resolve(SQLiteQueryLimits(maxRows: 1, maxBytes: maxBytes))
        let t = try table.quoted(), c = try column.quoted(), k = try keyColumn.quoted()
        guard let lengthRow = try queryOne("SELECT length(\(c)) FROM \(t) WHERE \(k) = ?", [key]) else {
            return nil
        }
        guard let length = try lengthRow.optionalInteger(0) else { return nil }
        guard length <= Int64(limit) else { throw .resultTooLarge(limit: limit) }
        guard let row = try queryOne("SELECT \(c) FROM \(t) WHERE \(k) = ?", [key], maxBytes: limit) else {
            return nil
        }
        switch row[0] {
        case .null: return nil
        case .blob(let bytes): return bytes
        case .text(let text): return Array(text.utf8)
        case let other: throw .typeMismatch(column: 0, expected: .blob, actual: other.kind)
        }
    }

    // MARK: Schema

    /// The database's `PRAGMA user_version`.
    public func userVersion() throws(SQLiteError) -> Int {
        try ensureUsable()
        guard case .integer(let version) = try core.scalarInternal("PRAGMA user_version") else { return 0 }
        return Int(version)
    }

    /// The number of statements currently in this connection's statement cache.
    public var cachedStatementCount: Int { core.cache.count }
}
