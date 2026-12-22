// SPDX-License-Identifier: Apache-2.0

// ReplicationProbe insert <db> <from> <count> <payload bytes>   one transaction per 100 rows
// ReplicationProbe delete <db> <from> <to>
// ReplicationProbe check <db>                                    rows, checksum, integrity
// ReplicationProbe checkpoint <db> <passive|truncate>

import Foundation
import SQLiteSwift

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { print("usage: see main.swift"); exit(2) }
let migrations = [SQLiteMigration(version: 1, name: "items", sql: """
    CREATE TABLE items (id INTEGER PRIMARY KEY, payload BLOB NOT NULL, digest INTEGER NOT NULL);
    """)]
let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: args[1]), migrations: migrations)

/// A payload whose checksum the check command can verify without the writer.
@Sendable func payload(_ id: Int64, _ size: Int) -> ([UInt8], Int64) {
    var state = UInt64(bitPattern: id) &* 0x9E37_79B9_7F4A_7C15
    var bytes = [UInt8](repeating: 0, count: size), sum: Int64 = 0
    for i in 0..<size {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        bytes[i] = UInt8(truncatingIfNeeded: state >> 33)
        sum = sum &+ Int64(bytes[i])
    }
    return (bytes, sum)
}

switch args[0] {
case "insert":
    let from = Int64(args[2])!, count = Int64(args[3])!, size = Int(args[4])!
    var id = from
    while id < from + count {
        let batch = Array(id..<min(id + 100, from + count))
        try await database.write { tx throws(SQLiteError) in
            for row in batch {
                let (bytes, sum) = payload(row, size)
                try tx.execute("INSERT INTO items VALUES (?, ?, ?)", [.integer(row), .blob(bytes), .integer(sum)])
            }
        }
        id += 100
    }
case "delete":
    let from = Int64(args[2])!, to = Int64(args[3])!
    try await database.write { tx throws(SQLiteError) in
        try tx.execute("DELETE FROM items WHERE id >= ? AND id < ?", [.integer(from), .integer(to)])
    }
case "check":
    // Recompute each row's checksum from its bytes in bounded pages: catches torn or stale pages.
    var after: Int64 = -1, rows: Int64 = 0, idsum: Int64 = 0, bad: Int64 = 0
    while true {
        let start = after
        let page = try await database.read { tx throws(SQLiteError) in
            try tx.query("SELECT id, payload, digest FROM items WHERE id > ? ORDER BY id LIMIT 500", [.integer(start)],
                         limits: SQLiteQueryLimits(maxRows: 500, maxBytes: 16 << 20))
        }
        guard let last = page.last else { break }
        for row in page {
            guard case .integer(let id) = row[0], case .blob(let bytes) = row[1], case .integer(let digest) = row[2] else {
                bad += 1; continue
            }
            rows += 1; idsum &+= id
            if bytes.reduce(Int64(0), { $0 &+ Int64($1) }) != digest { bad += 1 }
        }
        after = try last.integer(0)
    }
    let result = (rows, idsum, bad)
    let integrity = try await database.integrityCheck()
    print("rows=\(result.0) idsum=\(result.1) badrows=\(result.2) integrity=\(integrity.isIntact ? "ok" : "\(integrity)")")
case "checkpoint":
    let mode: SQLiteCheckpointMode = args.count > 2 && args[2] == "truncate" ? .truncate : .passive
    do {
        let r = try await database.checkpoint(mode)
        print("checkpoint \(args.count > 2 ? args[2] : "passive"): wal=\(r.walFrames) done=\(r.checkpointedFrames)")
    } catch {
        print("checkpoint failed: \(error)")
    }
default:
    print("unknown command"); exit(2)
}
await database.close()
