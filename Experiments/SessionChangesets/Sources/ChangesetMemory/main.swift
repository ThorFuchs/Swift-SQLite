// SPDX-License-Identifier: Apache-2.0

// Usage: ChangesetMemory <rows> <payload bytes> [insert|update]
// Captures one transaction of inserts and reports the session's memory, the changeset
// size and SQLite's peak heap for a one-shot apply versus a streaming apply in 4 KiB
// parts. Memory statistics must be on before SQLite initializes, hence a process.

import CSQLiteSession
import Foundation

let rows = Int(CommandLine.arguments.dropFirst().first ?? "") ?? 20_000
let payloadSize = Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 1000
let updates = CommandLine.arguments.dropFirst(3).first == "update"
precondition(csession_enable_memstatus() == SQLITE_OK)

let directory = NSTemporaryDirectory() + "changeset-memory-\(getpid())"
try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: directory) }
let schema = "PRAGMA journal_mode = WAL; CREATE TABLE kv (k INTEGER PRIMARY KEY, v BLOB NOT NULL);"

func open(_ name: String) -> OpaquePointer {
    var db: OpaquePointer?
    precondition(sqlite3_open("\(directory)/\(name).sqlite", &db) == SQLITE_OK)
    precondition(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
    return db!
}
func mib(_ bytes: Int64) -> String { String(format: "%.1f MiB", Double(bytes) / 1_048_576) }

let source = open("source")
var statement: OpaquePointer?
if updates {      // seed the rows first, so the session records old images of updates
    sqlite3_exec(source, "BEGIN", nil, nil, nil)
    sqlite3_prepare_v2(source, "INSERT INTO kv VALUES (?, randomblob(?))", -1, &statement, nil)
    for i in 0..<rows {
        sqlite3_bind_int64(statement, 1, Int64(i)); sqlite3_bind_int(statement, 2, Int32(payloadSize))
        precondition(sqlite3_step(statement) == SQLITE_DONE); sqlite3_reset(statement)
    }
    sqlite3_finalize(statement)
    sqlite3_exec(source, "COMMIT", nil, nil, nil)
}
var session: OpaquePointer?
precondition(sqlite3session_create(source, "main", &session) == SQLITE_OK)
precondition(sqlite3session_attach(session, "kv") == SQLITE_OK)
sqlite3_exec(source, "BEGIN", nil, nil, nil)
sqlite3_prepare_v2(source, updates ? "UPDATE kv SET v = randomblob(?2) WHERE k = ?1" : "INSERT INTO kv VALUES (?, randomblob(?))",
                   -1, &statement, nil)
for i in 0..<rows {
    sqlite3_bind_int64(statement, 1, Int64(i))
    sqlite3_bind_int(statement, 2, Int32(payloadSize))
    precondition(sqlite3_step(statement) == SQLITE_DONE)
    sqlite3_reset(statement)
}
sqlite3_finalize(statement)
sqlite3_exec(source, "COMMIT", nil, nil, nil)
let sessionMemory = sqlite3session_memory_used(session)
var size: Int32 = 0
var buffer: UnsafeMutableRawPointer?
precondition(sqlite3session_changeset(session, &size, &buffer) == SQLITE_OK)
let changeset = Array(UnsafeRawBufferPointer(start: buffer, count: Int(size)))
sqlite3_free(buffer)
sqlite3session_delete(session)
sqlite3_close(source)

print("\(updates ? "update" : "insert") \(rows) x \(payloadSize) B: session \(mib(sessionMemory)), changeset \(mib(Int64(changeset.count)))")
guard !updates else { exit(0) }   // applying updates needs targets holding the same old rows

let abort: @convention(c) (UnsafeMutableRawPointer?, Int32, OpaquePointer?) -> Int32 = { _, _, _ in SQLITE_CHANGESET_ABORT }

func measure(_ body: () -> Int32) -> Int64 {
    _ = sqlite3_memory_highwater(1)
    let base = sqlite3_memory_used()
    precondition(body() == SQLITE_OK)
    return sqlite3_memory_highwater(0) - base
}

let one = open("one-shot")
var copy = changeset
let oneShot = measure {
    copy.withUnsafeMutableBytes { sqlite3changeset_apply(one, Int32($0.count), $0.baseAddress, nil, abort, nil) }
}

final class Reader { var bytes: [UInt8]; var offset = 0; init(_ b: [UInt8]) { bytes = b } }
let reader = Reader(changeset)
let input: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>?) -> Int32 = { context, data, count in
    let r = Unmanaged<Reader>.fromOpaque(context!).takeUnretainedValue()
    let n = min(Int(count!.pointee), 4096, r.bytes.count - r.offset)
    r.bytes.withUnsafeBytes { data!.copyMemory(from: $0.baseAddress! + r.offset, byteCount: n) }
    r.offset += n
    count!.pointee = Int32(n)
    return SQLITE_OK
}
let streamed = open("streamed")
let streaming = measure {
    sqlite3changeset_apply_strm(streamed, input, Unmanaged.passUnretained(reader).toOpaque(), nil, abort, nil)
}
print("SQLite heap peak during apply: one-shot \(mib(oneShot)) (changeset held by the caller), streaming \(mib(streaming))")
