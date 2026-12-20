// SPDX-License-Identifier: Apache-2.0

import CSystemSQLite

/// A minimal, synchronous wrapper over the platform's own libsqlite3, for the
/// coexistence probe only. Not thread-safe; one connection per instance.
public final class SystemSQLite: @unchecked Sendable {
    public struct Failure: Error, CustomStringConvertible {
        public var code: Int32
        public var message: String
        public var description: String { "system sqlite3 error \(code): \(message)" }
    }

    public static var version: String { String(cString: sqlite3_libversion()) }
    public static var sourceID: String { String(cString: sqlite3_sourceid()) }
    public static var compileOptions: [String] {
        var options: [String] = []
        var index: Int32 = 0
        while let option = sqlite3_compileoption_get(index) {
            options.append(String(cString: option))
            index += 1
        }
        return options
    }

    /// Sets this library's process-wide soft heap limit and returns the previous one.
    @discardableResult
    public static func setSoftHeapLimit(_ bytes: Int64) -> Int64 { sqlite3_soft_heap_limit64(bytes) }

    private var db: OpaquePointer?

    public init(path: String) throws {
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close_v2(db)
            throw Failure(code: rc, message: message)
        }
    }

    deinit { sqlite3_close_v2(db) }

    public func execute(_ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw Failure(code: rc, message: String(cString: sqlite3_errmsg(db))) }
    }

    /// The first column of the first row as text, or nil.
    public func scalar(_ sql: String) throws -> String? {
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard rc == SQLITE_OK else { throw Failure(code: rc, message: String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }
}
