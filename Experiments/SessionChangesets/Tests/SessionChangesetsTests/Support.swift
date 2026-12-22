// SPDX-License-Identifier: Apache-2.0

import CSQLiteSession
import Foundation
import Testing

struct SQLiteFailure: Error, CustomStringConvertible {
    let code: Int32
    let message: String
    var description: String { "\(message) (\(code))" }
}

/// A plain connection on the candidate engine. Values are dumped as canonical strings,
/// so two databases (or a database and an oracle) compare exactly, bytes included.
final class DB {
    let handle: OpaquePointer
    let path: String

    init(_ path: String) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let db else { throw SQLiteFailure(code: rc, message: "open \(path)") }
        handle = db
        self.path = path
        try exec("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON")
    }

    deinit { sqlite3_close_v2(handle) }

    var message: String { String(cString: sqlite3_errmsg(handle)) }

    func exec(_ sql: String) throws {
        let rc = sqlite3_exec(handle, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw SQLiteFailure(code: rc, message: message) }
    }

    /// Runs one statement with bound values (Int64, Double, String, [UInt8] or nil).
    func run(_ sql: String, _ values: [Any?] = []) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteFailure(code: sqlite3_errcode(handle), message: message)
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let v as Int64: sqlite3_bind_int64(statement, index, v)
            case let v as Int: sqlite3_bind_int64(statement, index, Int64(v))
            case let v as Double: sqlite3_bind_double(statement, index, v)
            case let v as String: sqlite3_bind_text(statement, index, v, -1, SQLITE_TRANSIENT_)
            case let v as [UInt8]: v.withUnsafeBytes { _ = sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_) }
            default: sqlite3_bind_null(statement, index)
            }
        }
        let rc = sqlite3_step(statement)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw SQLiteFailure(code: rc, message: message) }
    }

    /// Every row of `sql`, each value as "type:value" (BLOBs in hex).
    func rows(_ sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteFailure(code: sqlite3_errcode(handle), message: message)
        }
        defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(statement)).map { DB.render(statement!, $0) })
        }
        return result
    }

    static func render(_ statement: OpaquePointer, _ column: Int32) -> String {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER: return "i:\(sqlite3_column_int64(statement, column))"
        case SQLITE_FLOAT: return "r:\(sqlite3_column_double(statement, column))"
        case SQLITE_TEXT: return "t:" + String(cString: sqlite3_column_text(statement, column))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let base = sqlite3_column_blob(statement, column) else { return "b:" }
            let bytes = UnsafeRawBufferPointer(start: base, count: count)
            return "b:" + bytes.map { String(format: "%02x", $0) }.joined()
        default: return "null"
        }
    }

    /// Every user table's rows in primary-key order, as the logical state.
    func state(_ tables: [String]) throws -> [String: [[String]]] {
        var result: [String: [[String]]] = [:]
        for table in tables { result[table] = try rows("SELECT * FROM \(table) ORDER BY 1, 2") }
        return result
    }
}

let SQLITE_TRANSIENT_ = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A fresh temporary directory for disposable databases.
final class Scratch {
    let path: String
    init() throws {
        path = NSTemporaryDirectory() + "session-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }
    func db(_ name: String, schema: String) throws -> DB {
        let db = try DB("\(path)/\(name).sqlite")
        try db.exec(schema)
        return db
    }
}

// MARK: Sessions

/// Records the changes `body` makes and returns them as a changeset.
/// `tables == nil` attaches every table (sqlite3session_attach(NULL)).
func capture(_ db: DB, tables: [String]?, _ body: () throws -> Void) throws -> [UInt8] {
    var session: OpaquePointer?
    var rc = sqlite3session_create(db.handle, "main", &session)
    guard rc == SQLITE_OK, let session else { throw SQLiteFailure(code: rc, message: "session_create") }
    defer { sqlite3session_delete(session) }
    if let tables {
        for table in tables {
            rc = sqlite3session_attach(session, table)
            guard rc == SQLITE_OK else { throw SQLiteFailure(code: rc, message: "attach \(table)") }
        }
    } else {
        rc = sqlite3session_attach(session, nil)
        guard rc == SQLITE_OK else { throw SQLiteFailure(code: rc, message: "attach all") }
    }
    try body()
    var size: Int32 = 0
    var buffer: UnsafeMutableRawPointer?
    rc = sqlite3session_changeset(session, &size, &buffer)
    guard rc == SQLITE_OK else { throw SQLiteFailure(code: rc, message: "changeset") }
    defer { sqlite3_free(buffer) }
    guard let buffer, size > 0 else { return [] }
    return Array(UnsafeRawBufferPointer(start: buffer, count: Int(size)))
}

struct Change: Equatable, CustomStringConvertible {
    let table: String
    let op: Int32
    var description: String {
        let name = [SQLITE_INSERT: "INSERT", SQLITE_UPDATE: "UPDATE", SQLITE_DELETE: "DELETE"][op] ?? "\(op)"
        return "\(name) \(table)"
    }
}

/// The table and operation of each change, in order.
func changes(_ changeset: [UInt8]) throws -> [Change] {
    guard !changeset.isEmpty else { return [] }
    var copy = changeset
    return try copy.withUnsafeMutableBytes { raw -> [Change] in
        var iterator: OpaquePointer?
        var rc = sqlite3changeset_start(&iterator, Int32(raw.count), raw.baseAddress)
        guard rc == SQLITE_OK else { throw SQLiteFailure(code: rc, message: "changeset_start") }
        defer { sqlite3changeset_finalize(iterator) }
        var result: [Change] = []
        while sqlite3changeset_next(iterator) == SQLITE_ROW {
            var table: UnsafePointer<CChar>?
            var columns: Int32 = 0, op: Int32 = 0, indirect: Int32 = 0
            rc = sqlite3changeset_op(iterator, &table, &columns, &op, &indirect)
            result.append(Change(table: String(cString: table!), op: op))
        }
        return result
    }
}

struct Conflict: Equatable, CustomStringConvertible {
    let kind: Int32
    let change: Change?
    var description: String {
        let name = [SQLITE_CHANGESET_DATA: "DATA", SQLITE_CHANGESET_NOTFOUND: "NOTFOUND",
                    SQLITE_CHANGESET_CONFLICT: "CONFLICT", SQLITE_CHANGESET_CONSTRAINT: "CONSTRAINT",
                    SQLITE_CHANGESET_FOREIGN_KEY: "FOREIGN_KEY"][kind] ?? "\(kind)"
        return "\(name) \(change.map(String.init(describing:)) ?? "-")"
    }
}

/// The result of applying a changeset: SQLite's result code and every conflict seen.
struct Applied {
    var rc: Int32
    var conflicts: [Conflict]
    var skippedTables: [String]
}

private final class ApplyContext {
    let decide: (Conflict) -> Int32
    let filter: (String) -> Bool
    var conflicts: [Conflict] = []
    var skipped: [String] = []
    var input: [UInt8] = []
    var inputOffset = 0
    var chunk = 0
    init(decide: @escaping (Conflict) -> Int32, filter: @escaping (String) -> Bool) {
        self.decide = decide
        self.filter = filter
    }
}

private let conflictHandler: @convention(c) (UnsafeMutableRawPointer?, Int32, OpaquePointer?) -> Int32 = { context, kind, iterator in
    let box = Unmanaged<ApplyContext>.fromOpaque(context!).takeUnretainedValue()
    var change: Change?
    if kind != SQLITE_CHANGESET_FOREIGN_KEY, let iterator {
        var table: UnsafePointer<CChar>?
        var columns: Int32 = 0, op: Int32 = 0, indirect: Int32 = 0
        if sqlite3changeset_op(iterator, &table, &columns, &op, &indirect) == SQLITE_OK, let table {
            change = Change(table: String(cString: table), op: op)
        }
    }
    let conflict = Conflict(kind: kind, change: change)
    box.conflicts.append(conflict)
    return box.decide(conflict)
}

private let filterHandler: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Int32 = { context, table in
    let box = Unmanaged<ApplyContext>.fromOpaque(context!).takeUnretainedValue()
    let name = table.map { String(cString: $0) } ?? ""
    let keep = box.filter(name)
    if !keep { box.skipped.append(name) }
    return keep ? 1 : 0
}

/// Applies a changeset with sqlite3changeset_apply_v2. `decide` answers each conflict
/// (OMIT, REPLACE or ABORT).
func apply(
    _ db: DB, _ changeset: [UInt8], flags: Int32 = 0,
    filter: @escaping (String) -> Bool = { _ in true },
    decide: @escaping (Conflict) -> Int32 = { _ in SQLITE_CHANGESET_ABORT }
) -> Applied {
    let box = ApplyContext(decide: decide, filter: filter)
    let context = Unmanaged.passUnretained(box).toOpaque()
    var copy = changeset
    let rc = copy.withUnsafeMutableBytes { raw in
        sqlite3changeset_apply_v2(db.handle, Int32(raw.count), raw.baseAddress, filterHandler, conflictHandler,
                                  context, nil, nil, flags)
    }
    return withExtendedLifetime(box) { Applied(rc: rc, conflicts: box.conflicts, skippedTables: box.skipped) }
}

private let inputHandler: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>?) -> Int32 = { context, data, size in
    let box = Unmanaged<ApplyContext>.fromOpaque(context!).takeUnretainedValue()
    let count = min(Int(size!.pointee), box.chunk, box.input.count - box.inputOffset)
    box.input.withUnsafeBytes { raw in
        data!.copyMemory(from: raw.baseAddress! + box.inputOffset, byteCount: count)
    }
    box.inputOffset += count
    size!.pointee = Int32(count)
    return SQLITE_OK
}

/// Applies a changeset through the streaming interface, `chunk` bytes per read.
func applyStreaming(_ db: DB, _ changeset: [UInt8], chunk: Int) -> Applied {
    let box = ApplyContext(decide: { _ in SQLITE_CHANGESET_ABORT }, filter: { _ in true })
    box.input = changeset
    box.chunk = chunk
    let context = Unmanaged.passUnretained(box).toOpaque()
    let rc = sqlite3changeset_apply_v2_strm(db.handle, inputHandler, context, filterHandler, conflictHandler,
                                            context, nil, nil, 0)
    return withExtendedLifetime(box) { Applied(rc: rc, conflicts: box.conflicts, skippedTables: box.skipped) }
}
