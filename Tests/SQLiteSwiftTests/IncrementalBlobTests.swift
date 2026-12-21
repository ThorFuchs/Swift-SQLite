// SPDX-License-Identifier: Apache-2.0

@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// Deterministic bytes, independent of SQLite, to compare every read against.
struct ByteGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {           // SplitMix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// `count` bytes, eight per step, so large fixtures stay cheap under sanitizers.
    static func bytes(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = ByteGenerator(seed: seed)
        var result = [UInt8](repeating: 0, count: count)
        var index = 0
        while index < count {
            var word = generator.next()
            for _ in 0..<min(8, count - index) {
                result[index] = UInt8(truncatingIfNeeded: word)
                word >>= 8
                index += 1
            }
        }
        return result
    }
}

let blobMigrations = [
    SQLiteMigration(version: 1, name: "blobs", sql: """
        CREATE TABLE blobs (id INTEGER PRIMARY KEY, body BLOB, label TEXT, n INTEGER);
        CREATE TABLE indexed (id INTEGER PRIMARY KEY, body BLOB);
        CREATE INDEX indexed_body ON indexed(body);
        CREATE TABLE keyed (id INTEGER PRIMARY KEY, body BLOB) WITHOUT ROWID;
        """),
]

private func withBlobs<T>(
    configure: (inout SQLiteConfiguration) -> Void = { _ in },
    _ body: (SQLiteDatabase, SQLiteTemporaryDirectory) async throws -> T
) async throws -> T {
    try await withDatabase(migrations: blobMigrations, configure: configure, body)
}

@Suite("A1: transaction-scoped incremental BLOB I/O", .tags(.limits), .timeLimit(.minutes(2)))
struct IncrementalBlobTests {
    @Test("zeroblob reserves a fixed size; staged writes and random ranges match independent bytes")
    func stagedWriteAndRandomRanges() async throws {
        let size = 200_000, part = 7_919        // parts don't divide the size evenly
        let expected = ByteGenerator.bytes(size, seed: 1)
        try await withBlobs { database, _ in
            let rowID = try await database.write { (tx) throws(SQLiteError) -> Int64 in
                let row = try tx.execute("INSERT INTO blobs (body) VALUES (zeroblob(?))", [.integer(Int64(size))])
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: row.lastInsertRowID, writable: true) {
                    (blob) throws(SQLiteError) in
                    #expect(blob.count == size && blob.isWritable)
                    for offset in stride(from: 0, to: size, by: part) {
                        try blob.write(Array(expected[offset..<min(offset + part, size)]), at: offset)
                    }
                    #expect(blob.count == size)                      // writes never resize
                }
                return row.lastInsertRowID
            }
            try await database.read { (tx) throws(SQLiteError) in
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: rowID) { (blob) throws(SQLiteError) in
                    var generator = ByteGenerator(seed: 2)
                    for _ in 0..<500 {
                        let offset = Int.random(in: 0...size, using: &generator)
                        let count = Int.random(in: 0...min(4096, size - offset), using: &generator)
                        #expect(try blob.read(at: offset, count: count) == Array(expected[offset..<offset + count]))
                    }
                    // A caller-owned buffer, no allocation per read.
                    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1024, alignment: 1)
                    defer { buffer.deallocate() }
                    try blob.read(at: size - 1024, into: buffer)
                    #expect(Array(buffer) == Array(expected[(size - 1024)...]))
                    #expect(try blob.read(at: size, count: 0) == [])   // EOF, empty
                }
                #expect(try tx.scalar("SELECT length(body) FROM blobs WHERE id = ?", [.integer(rowID)]) == .integer(Int64(size)))
            }
        }
    }

    @Test("Ranges outside the value, negative or overflowing, are refused; zero length is fine")
    func ranges() async throws {
        try await withBlobs { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("INSERT INTO blobs (id, body) VALUES (1, zeroblob(10)), (2, zeroblob(0))")
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1, writable: true) { (blob) throws(SQLiteError) in
                    for (offset, count) in [(11, 0), (10, 1), (5, 6), (-1, 1), (0, -1), (Int.max, 1), (1, Int.max)] {
                        #expect(throws: SQLiteError.self) { try blob.read(at: offset, count: count) }
                    }
                    let overflow = Self.failure { () throws(SQLiteError) in try blob.write([1, 2, 3], at: 8) }
                    #expect(overflow?.code == .invalidArgument)
                    try blob.write([], at: 10)
                    try blob.write([9], at: 9)
                    #expect(try blob.read(at: 0, count: 10) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 9])
                }
                let empty = try tx.withBlob(table: "blobs", column: "body", rowID: 2) { (blob) throws(SQLiteError) in
                    (blob.count, try blob.read(at: 0, count: 0))
                }
                #expect(empty?.0 == 0 && empty?.1 == [])
            }
        }
    }

    @Test("Only BLOB or TEXT values in rowid tables open; NULL and missing rows give nil")
    func validColumns() async throws {
        try await withBlobs { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("INSERT INTO blobs (id, body, label, n) VALUES (1, NULL, 'héllo', 7)")
                try tx.execute("INSERT INTO indexed (id, body) VALUES (1, x'0102')")
                try tx.execute("INSERT INTO keyed (id, body) VALUES (1, x'0102')")
                #expect(try tx.withBlob(table: "blobs", column: "body", rowID: 1) { $0.count } == nil)   // NULL
                #expect(try tx.withBlob(table: "blobs", column: "body", rowID: 9) { $0.count } == nil)   // no row
                let text = try tx.withBlob(table: "blobs", column: "label", rowID: 1) { (blob) throws(SQLiteError) in
                    try blob.read(at: 0, count: blob.count)
                }
                #expect(text == Array("héllo".utf8))                                                     // TEXT as bytes
                let integer = Self.failure { () throws(SQLiteError) in
                    try tx.withBlob(table: "blobs", column: "n", rowID: 1) { $0.count }
                }
                #expect(integer?.code == .typeMismatch)
                let withoutRowID = Self.failure { () throws(SQLiteError) in
                    try tx.withBlob(table: "keyed", column: "body", rowID: 1) { $0.count }
                }
                #expect(withoutRowID != nil)                                                             // refused by SQLite
                let indexed = Self.failure { () throws(SQLiteError) in
                    try tx.withBlob(table: "indexed", column: "body", rowID: 1, writable: true) { $0.count }
                }
                #expect(indexed?.code == .sqlite)                                                        // indexed column
                #expect(try tx.withBlob(table: "indexed", column: "body", rowID: 1) { $0.count } == 2)  // read-only is fine
                let injection = Self.failure { () throws(SQLiteError) in
                    try tx.withBlob(table: "blobs; DROP TABLE blobs", column: "body", rowID: 1) { $0.count }
                }
                #expect(injection != nil)
            }
            let readOnly = await caught {
                try await database.read { (tx) throws(SQLiteError) in
                    try tx.withBlob(table: "indexed", column: "body", rowID: 1, writable: true) { $0.count }
                }
            }
            #expect(readOnly?.code == .readOnly)
        }
    }

    @Test("Updating or deleting the row expires an open handle")
    func expiry() async throws {
        try await withBlobs { database, _ in
            try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("INSERT INTO blobs (id, body) VALUES (1, x'010203'), (2, x'040506')")
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (blob) throws(SQLiteError) in
                    #expect(try blob.read(at: 0, count: 3) == [1, 2, 3])
                    try tx.execute("UPDATE blobs SET body = x'09' WHERE id = 1")
                    let expired = Self.failure { () throws(SQLiteError) in try blob.read(at: 0, count: 1) }
                    #expect(expired?.code == .blobExpired)
                }
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: 2) { (blob) throws(SQLiteError) in
                    try tx.execute("DELETE FROM blobs WHERE id = 2")
                    let expired = Self.failure { () throws(SQLiteError) in try blob.read(at: 0, count: 1) }
                    #expect(expired?.code == .blobExpired)
                }
                // A new handle sees the new value.
                #expect(try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (b) throws(SQLiteError) in try b.read(at: 0, count: b.count) } == [9])
            }
        }
    }

    @Test("A handle can't outlive its closure, and its transaction still commits")
    func scoped() async throws {
        try await withBlobs { database, _ in
            let used = try await database.write { (tx) throws(SQLiteError) -> Bool in
                try tx.execute("INSERT INTO blobs (id, body) VALUES (1, x'0102')")
                var escaped: SQLiteBlob?
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1) { escaped = $0 }
                let afterward = Self.failure { () throws(SQLiteError) in try escaped?.read(at: 0, count: 1) }
                #expect(afterward?.code == .misuse)
                // The handle was closed, so this write transaction commits.
                try tx.execute("INSERT INTO blobs (id, body) VALUES (2, x'03')")
                return true
            }
            #expect(used)
            // A read transaction with a handle open in its closure commits too.
            let read = try await database.read { (tx) throws(SQLiteError) in
                try tx.withBlob(table: "blobs", column: "body", rowID: 2) { (b) throws(SQLiteError) in try b.read(at: 0, count: 1) }
            }
            #expect(read == [3])
            // A body that throws still closes the handle.
            let thrown = await caught {
                try await database.read { (tx) throws(SQLiteError) in
                    try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (_) throws(SQLiteError) -> Int in
                        throw .invalidArgument("stop")
                    }
                }
            }
            #expect(thrown?.code == .invalidArgument)
            #expect(try await database.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM blobs") } == .integer(2))
        }
    }

    @Test("Blob writes roll back with their transaction")
    func rollback() async throws {
        try await withBlobs { database, _ in
            try await database.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO blobs (id, body) VALUES (1, x'00000000')") }
            try await database.writeOrRollback { (tx) throws(SQLiteError) -> SQLiteTransactionOutcome<Void> in
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1, writable: true) { (b) throws(SQLiteError) in try b.write([1, 2], at: 0) }
                return .rollback(())
            }
            let failed = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1, writable: true) { (b) throws(SQLiteError) in try b.write([3, 4], at: 2) }
                    try tx.execute("INSERT INTO blobs (id) VALUES (1)")             // duplicate: the transaction fails
                }
            }
            #expect(failed?.code == .constraint)
            let bytes = try await database.read { (tx) throws(SQLiteError) in
                try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (b) throws(SQLiteError) in try b.read(at: 0, count: 4) }
            }
            #expect(bytes == [0, 0, 0, 0])
        }
    }

    @Test("A reader's handle keeps its snapshot while the writer commits")
    func readerSnapshot() async throws {
        try await withBlobs { database, _ in
            try await database.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO blobs (id, body) VALUES (1, x'0101')") }
            let latch = SQLiteTestLatch()
            let reader = Task {
                try await database.read { (tx) throws(SQLiteError) in
                    try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (blob) throws(SQLiteError) -> ([UInt8], [UInt8]) in
                        let before = try blob.read(at: 0, count: 2)
                        latch.markEntered()
                        _ = latch.blockingWait()
                        return (before, try blob.read(at: 0, count: 2))
                    }
                }
            }
            #expect(await latch.waitUntilEntered())
            try await database.write { (tx) throws(SQLiteError) in
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1, writable: true) { (b) throws(SQLiteError) in try b.write([2, 2], at: 0) }
            }
            latch.open()
            let seen = try #require(try await reader.value)
            #expect(seen.0 == [1, 1] && seen.1 == [1, 1])                   // the reader's snapshot
            let now = try await database.read { (tx) throws(SQLiteError) in
                try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (b) throws(SQLiteError) in try b.read(at: 0, count: 2) }
            }
            #expect(now == [2, 2])
        }
    }

    @Test("Cancellation stops the next handle call and rolls the write back")
    func cancellation() async throws {
        try await withBlobs { database, _ in
            try await database.write { (tx) throws(SQLiteError) in try tx.execute("INSERT INTO blobs (id, body) VALUES (1, zeroblob(4))") }
            let latch = SQLiteTestLatch()
            let writer = Task {
                try await database.write { (tx) throws(SQLiteError) in
                    _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1, writable: true) { (blob) throws(SQLiteError) in
                        try blob.write([1], at: 0)
                        latch.markEntered()
                        _ = latch.blockingWait()
                        try blob.write([2], at: 1)                           // cancelled: throws
                    }
                }
            }
            #expect(await latch.waitUntilEntered())
            writer.cancel()
            latch.open()
            let result = await writer.result
            guard case .failure(let error) = result else { Issue.record("write succeeded"); return }
            #expect(error as? SQLiteError == .interrupted)
            let bytes = try await database.read { (tx) throws(SQLiteError) in
                try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (b) throws(SQLiteError) in try b.read(at: 0, count: 4) }
            }
            #expect(bytes == [0, 0, 0, 0])
        }
    }

    @Test("zeroblob and reads respect the configured length limit")
    func lengthLimit() async throws {
        try await withBlobs(configure: { $0.limits.hardMaxResultBytes = 64 << 10; $0.limits.defaultMaxResultBytes = 64 << 10 }) {
            database, _ in
            let tooBig = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.execute("INSERT INTO blobs (body) VALUES (zeroblob(?))", [.integer(Int64(64 << 10) + 1)])
                }
            }
            #expect(tooBig?.code == .tooBig)                                // incremental I/O doesn't lift the limit
            try await database.write { (tx) throws(SQLiteError) in
                try tx.execute("INSERT INTO blobs (id, body) VALUES (1, zeroblob(?))", [.integer(Int64(60 << 10))])
                _ = try tx.withBlob(table: "blobs", column: "body", rowID: 1) { (blob) throws(SQLiteError) in
                    #expect(try blob.read(at: 0, count: 60 << 10).count == 60 << 10)
                }
            }
        }
    }

    /// The error a synchronous typed-throws operation threw, or `nil`.
    static func failure<T>(_ operation: () throws(SQLiteError) -> T) -> SQLiteError? {
        do {
            _ = try operation()
            return nil
        } catch {
            return error
        }
    }
}
