// SPDX-License-Identifier: Apache-2.0
//
// A minimal C-API wrapper for the probe. The experiment talks to the prefixed
// engine directly so it can open unregistered, read-only and query-only
// connections side by side; SQLiteSwift has no per-connection extension hook yet.
import CVectorEngine

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct SQLFailure: Error, CustomStringConvertible {
    var code: Int32
    var message: String
    var description: String { "\(code): \(message)" }
}

enum Value: Equatable {
    case null, integer(Int64), real(Double), text(String), blob([UInt8])
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Connection {
    let handle: OpaquePointer

    init(_ path: String, flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close_v2(db)
            throw SQLFailure(code: rc, message: message)
        }
        handle = db
    }

    isolated deinit { sqlite3_close_v2(handle) }

    /// Registers SQLite-Vector on this connection only (static, no loadable extension).
    func registerVector() throws {
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_vector_init(handle, &error, nil)
        defer { sqlite3_free(error) }
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            throw SQLFailure(code: rc, message: message)
        }
    }

    func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        defer { sqlite3_free(error) }
        guard rc == SQLITE_OK else {
            throw SQLFailure(code: rc, message: error.map { String(cString: $0) } ?? "")
        }
    }

    @discardableResult
    func query(_ sql: String, _ bindings: [Value] = []) throws -> [[Value]] {
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard rc == SQLITE_OK, let statement else {
            throw SQLFailure(code: rc, message: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .null: sqlite3_bind_null(statement, index)
            case .integer(let v): sqlite3_bind_int64(statement, index, v)
            case .real(let v): sqlite3_bind_double(statement, index, v)
            case .text(let v): sqlite3_bind_text(statement, index, v, -1, transient)
            case .blob(let v):
                _ = v.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient) }
            }
        }
        var rows: [[Value]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw SQLFailure(code: step, message: String(cString: sqlite3_errmsg(handle)))
            }
            var row: [Value] = []
            for column in 0..<sqlite3_column_count(statement) {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row.append(.integer(sqlite3_column_int64(statement, column)))
                case SQLITE_FLOAT: row.append(.real(sqlite3_column_double(statement, column)))
                case SQLITE_TEXT: row.append(.text(String(cString: sqlite3_column_text(statement, column))))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    let bytes = sqlite3_column_blob(statement, column)
                    row.append(.blob(bytes.map { Array(UnsafeRawBufferPointer(start: $0, count: count)) } ?? []))
                default: row.append(.null)
                }
            }
            rows.append(row)
        }
        return rows
    }

    func ids(_ sql: String, _ bindings: [Value] = []) throws -> [Int64] {
        try query(sql, bindings).compactMap { if case .integer(let id) = $0.first { id } else { nil } }
    }

    func text(_ sql: String) throws -> String? {
        if case .text(let value) = try query(sql).first?.first { value } else { nil }
    }
}

func engineVersion() -> String { String(cString: sqlite3_libversion()) }
