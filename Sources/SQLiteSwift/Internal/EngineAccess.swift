// SPDX-License-Identifier: Apache-2.0

/// What a product of this package needs to call the engine's C API inside a
/// transaction. The connection handle never becomes public.
extension SQLiteTransaction {
    /// The raw `sqlite3*` of this transaction's connection, after the usual checks
    /// (still inside the closure, not cancelled, within its limits). Use it only on
    /// the transaction's thread and don't keep it.
    package func connectionHandle() throws(SQLiteError) -> OpaquePointer {
        try ensureUsable()
        return try core.handle()
    }

    /// The error for a result code of a C call on this connection. A call stopped by
    /// cancellation, the deadline or the instruction budget reports that cause.
    package func engineError(_ code: Int32) -> SQLiteError { core.error(code) }

    /// Finalizes the cached statements. A statement keeps the plan it was prepared
    /// with, also after something changed how SQLite must plan it.
    package func discardCachedStatements() { core.cache.finalizeAll() }

    /// Runs `body` in a savepoint and undoes its changes if it throws, also when the
    /// operation was stopped.
    package func withSavepoint<T>(_ body: () throws(SQLiteError) -> T) throws(SQLiteError) -> T {
        try ensureUsable()
        try core.execFinishing("SAVEPOINT sqliteswift_internal")
        do throws(SQLiteError) {
            let result = try body()
            try core.execFinishing("RELEASE sqliteswift_internal")
            return result
        } catch {
            try? core.execFinishing("ROLLBACK TO sqliteswift_internal")
            try? core.execFinishing("RELEASE sqliteswift_internal")
            throw error
        }
    }
}
