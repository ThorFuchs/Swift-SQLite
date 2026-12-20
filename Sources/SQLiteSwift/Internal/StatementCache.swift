// SPDX-License-Identifier: Apache-2.0

#if IsolatedEngine
internal import CSQLiteSwiftIsolated
#elseif os(Linux)
internal import CSQLiteSwift
#else
internal import SQLite3
#endif

/// A bounded least-recently-used cache of prepared statements for one connection.
///
/// Used only on the connection's worker thread. Evicted statements are finalized.
/// Statements are keyed by the exact UTF-8 bytes of their SQL: Swift's `String`
/// equality treats canonically equivalent text as equal, SQLite doesn't.
final class SQLiteStatementCache {
    /// The SQL text's exact UTF-8 bytes.
    struct Key: Hashable {
        let bytes: [UInt8]
        init(_ sql: String) { bytes = Array(sql.utf8) }
    }

    let capacity: Int
    private var statements: [Key: OpaquePointer] = [:]
    /// Least recently used first.
    private var order: [Key] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    var count: Int { statements.count }

    func lookup(_ text: String) -> OpaquePointer? {
        let sql = Key(text)
        guard let statement = statements[sql] else { return nil }
        if let index = order.firstIndex(of: sql), index != order.count - 1 {
            order.remove(at: index)
            order.append(sql)
        }
        return statement
    }

    /// Stores a statement. Returns `false` (and leaves ownership with the caller) if
    /// caching is disabled.
    func insert(_ text: String, _ statement: OpaquePointer) -> Bool {
        guard capacity > 0 else { return false }
        let sql = Key(text)
        if let existing = statements[sql] {
            sqlite3_finalize(existing)
            order.removeAll { $0 == sql }
        }
        while statements.count >= capacity, let oldest = order.first {
            order.removeFirst()
            if let evicted = statements.removeValue(forKey: oldest) {
                sqlite3_finalize(evicted)
            }
        }
        statements[sql] = statement
        order.append(sql)
        return true
    }

    func finalizeAll() {
        for statement in statements.values {
            sqlite3_finalize(statement)
        }
        statements.removeAll()
        order.removeAll()
    }
}
