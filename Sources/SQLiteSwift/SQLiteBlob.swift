// SPDX-License-Identifier: Apache-2.0

#if IsolatedEngine
internal import CSQLiteSwiftIsolated
#elseif os(Linux)
internal import CSQLiteSwift
#else
internal import SQLite3
#endif

extension SQLiteTransaction {
    /// Opens one BLOB or TEXT value for incremental reads and writes, and closes it
    /// when `body` returns.
    ///
    /// Use it to read ranges of a large value without loading all of it, or to fill a
    /// value in parts after inserting `zeroblob(n)`. The value's size is fixed: writes
    /// change bytes in place and never grow or shrink it. Values are still bounded by
    /// ``SQLiteLimits/hardMaxResultBytes`` (also `SQLITE_LIMIT_LENGTH`); for larger
    /// objects store immutable chunk rows instead.
    ///
    /// ```swift
    /// let rowID = try await database.write { tx throws(SQLiteError) in
    ///     let row = try tx.execute("INSERT INTO assets (body) VALUES (zeroblob(?))", [.integer(Int64(size))])
    ///     try tx.withBlob(table: "assets", column: "body", rowID: row.lastInsertRowID, writable: true) {
    ///         blob throws(SQLiteError) in
    ///         for (offset, part) in parts { try blob.write(part, at: offset) }
    ///     }
    ///     return row.lastInsertRowID
    /// }
    /// ```
    ///
    /// The handle is valid only inside `body`, on this transaction's thread; afterwards
    /// every call throws ``SQLiteError/Code/misuse``. Reads see this transaction's
    /// snapshot. Each call first checks for cancellation, the deadline and the
    /// instruction budget.
    ///
    /// - Parameters:
    ///   - table: A rowid table (not `WITHOUT ROWID`, not a view or virtual table).
    ///   - column: A BLOB or TEXT column. Writable handles can't open indexed columns.
    ///   - rowID: The row's rowid.
    ///   - writable: Whether `body` may write. Only in a write transaction.
    ///   - body: The work on the open value.
    /// - Returns: What `body` returned, or `nil` if there is no such row or the value
    ///   is NULL (then `body` doesn't run).
    /// - Throws: ``SQLiteError/Code/typeMismatch`` for an INTEGER or REAL value,
    ///   ``SQLiteError/Code/readOnly`` for a writable handle in a read transaction,
    ///   ``SQLiteError/Code/sqlite`` when SQLite refuses the table or column, and what
    ///   `body` threw.
    public func withBlob<T>(
        table: SQLiteIdentifier, column: SQLiteIdentifier, rowID: Int64, writable: Bool = false,
        _ body: (SQLiteBlob) throws(SQLiteError) -> T
    ) throws(SQLiteError) -> T? {
        try ensureUsable()
        if writable, kind == .read {
            throw .readOnly("a read transaction cannot open a writable BLOB handle")
        }
        let t = try table.quoted(), c = try column.quoted()
        guard let row = try queryOne("SELECT typeof(\(c)) FROM \(t) WHERE rowid = ?", [.integer(rowID)]) else {
            return nil
        }
        switch try row.text(0) {
        case "null": return nil
        case "blob", "text": break
        case "integer": throw .typeMismatch(column: 0, expected: .blob, actual: .integer)
        default: throw .typeMismatch(column: 0, expected: .blob, actual: .real)
        }
        let db = try core.handle()
        var handle: OpaquePointer?
        let rc = sqlite3_blob_open(db, "main", table.name, column.name, rowID, writable ? 1 : 0, &handle)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_blob_close(handle) }
            throw core.error(rc)
        }
        let blob = SQLiteBlob(transaction: self, handle: handle, writable: writable)
        defer { blob.close() }
        return try body(blob)
    }
}

/// An open incremental BLOB handle, passed to the closure of
/// ``SQLiteTransaction/withBlob(table:column:rowID:writable:_:)``.
///
/// It isn't `Sendable` and is valid only inside that closure. Offsets and sizes are
/// in bytes; every range must lie within ``count``.
public final class SQLiteBlob {
    /// The value's size in bytes. It never changes while the handle is open.
    public let count: Int
    /// Whether `write(_:at:)` is allowed.
    public let isWritable: Bool
    private let transaction: SQLiteTransaction
    private var handle: OpaquePointer?

    init(transaction: SQLiteTransaction, handle: OpaquePointer, writable: Bool) {
        self.transaction = transaction
        self.handle = handle
        self.isWritable = writable
        self.count = Int(sqlite3_blob_bytes(handle))
    }

    deinit { close() }

    func close() {
        if let handle { sqlite3_blob_close(handle) }
        handle = nil
    }

    private func open(_ offset: Int, _ length: Int) throws(SQLiteError) -> OpaquePointer {
        guard let handle else { throw .misuse("a BLOB handle was used after its closure returned") }
        try transaction.ensureUsable()
        guard offset >= 0, length >= 0, offset <= count, length <= count - offset else {
            throw .invalidArgument("range \(offset)..<\(offset &+ length) is outside the value's \(count) bytes")
        }
        return handle
    }

    private func check(_ rc: Int32) throws(SQLiteError) {
        guard rc != SQLITE_OK else { return }
        if rc & 0xFF == SQLITE_ABORT {
            throw .blobExpired("the row changed while its BLOB handle was open")
        }
        throw transaction.core.error(rc)
    }

    /// Reads `count` bytes starting at `offset`.
    ///
    /// - Throws: ``SQLiteError/Code/invalidArgument`` for a range outside the value or
    ///   longer than ``SQLiteLimits/hardMaxResultBytes``,
    ///   ``SQLiteError/Code/blobExpired`` after the row changed, and
    ///   ``SQLiteError/Code/misuse`` after the closure returned.
    public func read(at offset: Int, count length: Int) throws(SQLiteError) -> [UInt8] {
        let handle = try open(offset, length)
        let cap = transaction.limits.hardMaxResultBytes
        guard length <= cap else {
            throw .invalidArgument("a read of \(length) bytes is over the hard cap of \(cap)")
        }
        guard length > 0 else { return [] }
        var rc: Int32 = SQLITE_OK
        let bytes = [UInt8](unsafeUninitializedCapacity: length) { buffer, initialized in
            rc = sqlite3_blob_read(handle, buffer.baseAddress, Int32(length), Int32(offset))
            initialized = rc == SQLITE_OK ? length : 0
        }
        try check(rc)
        return bytes
    }

    /// Reads `buffer.count` bytes starting at `offset` into `buffer`, without
    /// allocating.
    ///
    /// - Throws: As ``read(at:count:)``.
    public func read(at offset: Int, into buffer: UnsafeMutableRawBufferPointer) throws(SQLiteError) {
        let handle = try open(offset, buffer.count)
        guard buffer.count > 0, let base = buffer.baseAddress else { return }
        try check(sqlite3_blob_read(handle, base, Int32(buffer.count), Int32(offset)))
    }

    /// Overwrites `bytes.count` bytes starting at `offset`. The size doesn't change.
    ///
    /// The write belongs to the transaction: it commits or rolls back with it.
    ///
    /// - Throws: ``SQLiteError/Code/readOnly`` for a read-only handle,
    ///   ``SQLiteError/Code/invalidArgument`` for a range outside the value,
    ///   ``SQLiteError/Code/blobExpired`` after the row changed, and
    ///   ``SQLiteError/Code/misuse`` after the closure returned.
    public func write(_ bytes: UnsafeRawBufferPointer, at offset: Int) throws(SQLiteError) {
        let handle = try open(offset, bytes.count)
        guard isWritable else { throw .readOnly("the BLOB handle was opened read-only") }
        guard bytes.count > 0, let base = bytes.baseAddress else { return }
        try check(sqlite3_blob_write(handle, base, Int32(bytes.count), Int32(offset)))
    }

    /// Overwrites `bytes.count` bytes starting at `offset`. The size doesn't change.
    ///
    /// - Throws: As ``write(_:at:)-(UnsafeRawBufferPointer,_)``.
    public func write(_ bytes: [UInt8], at offset: Int) throws(SQLiteError) {
        let result: Result<Void, SQLiteError> = bytes.withUnsafeBytes { buffer in
            do throws(SQLiteError) {
                try write(buffer, at: offset)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        try result.get()
    }
}
