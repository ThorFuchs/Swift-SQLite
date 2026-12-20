// SPDX-License-Identifier: Apache-2.0

@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing

// Objects larger than one row: immutable chunk rows, staged, verified and then
// published atomically. The schema and the store below are an application's, not the
// engine's: the core provides only transactions, bounded reads and BLOB handles.

let assetMigrations = [
    SQLiteMigration(version: 1, name: "assets", sql: """
        CREATE TABLE uploads (
            id INTEGER PRIMARY KEY,
            started_at INTEGER NOT NULL,
            state TEXT NOT NULL DEFAULT 'staging' CHECK (state IN ('staging', 'published'))
        );
        CREATE TABLE chunks (
            id INTEGER PRIMARY KEY,
            upload_id INTEGER NOT NULL REFERENCES uploads(id) ON DELETE CASCADE,
            seq INTEGER NOT NULL,
            offset INTEGER NOT NULL,
            data BLOB NOT NULL,
            UNIQUE (upload_id, seq)
        );
        CREATE TRIGGER chunks_are_immutable BEFORE UPDATE ON chunks
        BEGIN SELECT RAISE(ABORT, 'chunks are immutable'); END;
        CREATE TABLE assets (
            name TEXT PRIMARY KEY,
            upload_id INTEGER NOT NULL UNIQUE REFERENCES uploads(id),
            length INTEGER NOT NULL,
            digest BLOB NOT NULL CHECK (length(digest) = 32)
        );
        """),
]

enum AssetError: Error, Equatable {
    case notStaging, outOfOrder, lengthMismatch, digestMismatch, changedSinceVerification
}

/// A minimal chunked asset store over raw transactions.
struct ChunkedAssets: Sendable {
    let database: SQLiteDatabase
    /// The bytes read per BLOB call while verifying or serving a range.
    let readBuffer = 16 << 10

    func begin(at time: Int64) async throws -> Int64 {
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("INSERT INTO uploads (started_at) VALUES (?)", [.integer(time)]).lastInsertRowID
        }
    }

    /// Where an interrupted upload continues: the next sequence number and offset.
    func resumePoint(_ upload: Int64) async throws -> (seq: Int64, offset: Int64) {
        try await database.read { (tx) throws(SQLiteError) in
            let row = try tx.queryOne(
                "SELECT count(*), coalesce(sum(length(data)), 0) FROM chunks WHERE upload_id = ?", [.integer(upload)])
            return (try row?.integer(0) ?? 0, try row?.integer(1) ?? 0)
        }
    }

    /// Appends one chunk in its own short write transaction. The producer's I/O
    /// happens before, outside any transaction.
    func append(_ upload: Int64, seq: Int64, offset: Int64, _ data: [UInt8]) async throws {
        let outcome = try await database.write { (tx) throws(SQLiteError) -> AssetError? in
            guard try tx.scalar("SELECT state FROM uploads WHERE id = ?", [.integer(upload)]) == .text("staging") else {
                return .notStaging
            }
            let next = try tx.queryOne(
                "SELECT count(*), coalesce(sum(length(data)), 0) FROM chunks WHERE upload_id = ?", [.integer(upload)])
            guard try next?.integer(0) == seq, try next?.integer(1) == offset else { return .outOfOrder }
            try tx.execute(
                "INSERT INTO chunks (upload_id, seq, offset, data) VALUES (?, ?, ?, ?)",
                [.integer(upload), .integer(seq), .integer(offset), .blob(data)])
            return nil
        }
        if let outcome { throw outcome }
    }

    /// Verifies length and digest in one read snapshot, then publishes in one short
    /// write transaction that checks nothing changed in between.
    func publish(_ upload: Int64, as name: String, length: Int64, digest: [UInt8]) async throws {
        let readBuffer = self.readBuffer
        let verified = try await database.read { (tx) throws(SQLiteError) -> (Int64, Int64, [UInt8]) in
            let chunks = try tx.query(
                "SELECT id, offset, length(data) FROM chunks WHERE upload_id = ? ORDER BY seq", [.integer(upload)],
                limits: SQLiteQueryLimits(maxRows: 1 << 20))
            var hasher = SHA256(), expected: Int64 = 0
            for chunk in chunks {
                guard try chunk.integer(1) == expected else { throw .invalidStoredValue(column: "offset", reason: "chunk offsets have a gap") }
                _ = try tx.withBlob(table: "chunks", column: "data", rowID: try chunk.integer(0)) { (blob) throws(SQLiteError) in
                    var offset = 0
                    while offset < blob.count {
                        let count = min(readBuffer, blob.count - offset)
                        hasher.update(try blob.read(at: offset, count: count))
                        offset += count
                    }
                }
                expected += try chunk.integer(2)
            }
            return (Int64(chunks.count), expected, hasher.finalize())
        }
        guard verified.1 == length else { throw AssetError.lengthMismatch }
        guard verified.2 == digest else { throw AssetError.digestMismatch }
        let outcome = try await database.write { (tx) throws(SQLiteError) -> AssetError? in
            guard try tx.scalar("SELECT state FROM uploads WHERE id = ?", [.integer(upload)]) == .text("staging") else {
                return .notStaging
            }
            let now = try tx.queryOne(
                "SELECT count(*), coalesce(sum(length(data)), 0) FROM chunks WHERE upload_id = ?", [.integer(upload)])
            guard try now?.integer(0) == verified.0, try now?.integer(1) == verified.1 else { return .changedSinceVerification }
            try tx.execute(
                "INSERT INTO assets (name, upload_id, length, digest) VALUES (?, ?, ?, ?)",
                [.text(name), .integer(upload), .integer(length), .blob(digest)])
            try tx.execute("UPDATE uploads SET state = 'published' WHERE id = ?", [.integer(upload)])
            return nil
        }
        if let outcome { throw outcome }
    }

    /// The public read path: a range of a published asset, or `nil`. Staged content is
    /// never reachable here. Reads only the chunks the range covers, in bounded parts.
    func read(_ name: String, at offset: Int64, count: Int64) async throws -> [UInt8]? {
        try await database.read { (tx) throws(SQLiteError) -> [UInt8]? in
            guard let asset = try tx.queryOne("SELECT upload_id, length FROM assets WHERE name = ?", [.text(name)]) else {
                return nil
            }
            let end = offset + count
            guard offset >= 0, count >= 0, end <= (try asset.integer(1)) else {
                throw .invalidArgument("range outside the asset")
            }
            let chunks = try tx.query("""
                SELECT id, offset FROM chunks
                WHERE upload_id = ? AND offset < ? AND offset + length(data) > ? ORDER BY seq
                """, [.integer(try asset.integer(0)), .integer(end), .integer(offset)])
            var bytes: [UInt8] = []
            bytes.reserveCapacity(Int(count))
            for chunk in chunks {
                let start = try chunk.integer(1)
                _ = try tx.withBlob(table: "chunks", column: "data", rowID: try chunk.integer(0)) { (blob) throws(SQLiteError) in
                    let from = max(offset, start) - start, to = min(end, start + Int64(blob.count)) - start
                    bytes += try blob.read(at: Int(from), count: Int(to - from))
                }
            }
            return bytes
        }
    }

    /// Removes uploads still staging that started before `cutoff`, with their chunks.
    @discardableResult
    func removeAbandoned(before cutoff: Int64) async throws -> Int {
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("DELETE FROM uploads WHERE state = 'staging' AND started_at < ?", [.integer(cutoff)]).changedRows
        }
    }

    /// Feeds pieces of any size into chunks of `chunkSize` and appends them.
    func upload(_ upload: Int64, pieces: [[UInt8]], chunkSize: Int, from start: (seq: Int64, offset: Int64) = (0, 0)) async throws {
        var (seq, offset) = start
        var buffer: [UInt8] = []
        for piece in pieces {
            buffer += piece
            while buffer.count >= chunkSize {
                try await append(upload, seq: seq, offset: offset, Array(buffer.prefix(chunkSize)))
                buffer.removeFirst(chunkSize)
                seq += 1
                offset += Int64(chunkSize)
            }
        }
        if !buffer.isEmpty { try await append(upload, seq: seq, offset: offset, buffer) }
    }
}

/// Splits bytes into pieces of seeded, uneven sizes, as a producer of unknown length would.
func pieces(_ bytes: [UInt8], seed: UInt64) -> [[UInt8]] {
    var generator = ByteGenerator(seed: seed)
    var result: [[UInt8]] = [], index = 0
    while index < bytes.count {
        let size = min(Int.random(in: 1...20_000, using: &generator), bytes.count - index)
        result.append(Array(bytes[index..<index + size]))
        index += size
    }
    return result
}

@Suite("A1: chunked assets over the row limit", .tags(.limits, .durability), .serialized, .timeLimit(.minutes(2)))
struct ChunkedAssetTests {
    /// A 64 KiB row limit, and chunks safely below it after row overhead.
    static let limit = 64 << 10, chunkSize = 48 << 10
    static func configure(_ c: inout SQLiteConfiguration) {
        c.limits.hardMaxResultBytes = limit
        c.limits.defaultMaxResultBytes = limit
    }

    private func withAssets<T>(_ body: (ChunkedAssets, SQLiteDatabase) async throws -> T) async throws -> T {
        try await withDatabase(migrations: assetMigrations, configure: Self.configure) { database, _ in
            try await body(ChunkedAssets(database: database), database)
        }
    }

    @Test("SHA-256 matches the FIPS 180-4 examples")
    func sha256() {
        let hex = { (bytes: [UInt8]) in bytes.map { String($0, radix: 16).count == 1 ? "0" + String($0, radix: 16) : String($0, radix: 16) }.joined() }
        #expect(hex(SHA256.hash(Array("abc".utf8))) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(hex(SHA256.hash([UInt8]())) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let long = Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)
        #expect(hex(SHA256.hash(long)) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    @Test("An object of unknown size over the row limit is staged, verified, published and read by range")
    func publishAndReadRanges() async throws {
        let size = 400_003                                         // about six times the row limit
        let expected = ByteGenerator.bytes(size, seed: 7)
        try await withAssets { assets, database in
            // One row can't hold it.
            let tooBig = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.execute("INSERT INTO uploads (started_at) VALUES (0)")
                    try tx.execute("INSERT INTO chunks (upload_id, seq, offset, data) VALUES (1, 0, 0, ?)", [.blob(expected)])
                }
            }
            #expect(tooBig?.code == .resultTooLarge)

            let upload = try await assets.begin(at: 100)
            try await assets.upload(upload, pieces: pieces(expected, seed: 8), chunkSize: Self.chunkSize)
            #expect(try await assets.read("movie", at: 0, count: 1) == nil)             // staged: not public
            try await assets.publish(upload, as: "movie", length: Int64(size), digest: SHA256.hash(expected))

            var generator = ByteGenerator(seed: 9)
            for _ in 0..<100 {
                let offset = Int.random(in: 0...size, using: &generator)
                let count = Int.random(in: 0...min(3 * Self.chunkSize, size - offset), using: &generator)
                let range = try await assets.read("movie", at: Int64(offset), count: Int64(count))
                #expect(range == Array(expected[offset..<offset + count]))
            }
            let chunkCount = try await database.read { (tx) throws(SQLiteError) in
                try tx.scalar("SELECT count(*), max(length(data)) FROM chunks WHERE upload_id = ?", [.integer(upload)])
            }
            #expect(chunkCount == .integer(Int64((size + Self.chunkSize - 1) / Self.chunkSize)))
        }
    }

    @Test("Readers never see a staged object, even while it is being written")
    func noPartialContent() async throws {
        let expected = ByteGenerator.bytes(300_000, seed: 11)
        try await withAssets { assets, _ in
            let upload = try await assets.begin(at: 1)
            let parts = pieces(expected, seed: 12)
            let writer = Task { try await assets.upload(upload, pieces: parts, chunkSize: Self.chunkSize) }
            for _ in 0..<50 { #expect(try await assets.read("doc", at: 0, count: 0) == nil) }
            try await writer.value
            #expect(try await assets.read("doc", at: 0, count: 0) == nil)
            try await assets.publish(upload, as: "doc", length: Int64(expected.count), digest: SHA256.hash(expected))
            #expect(try await assets.read("doc", at: 0, count: Int64(expected.count)) == expected)
        }
    }

    @Test("An upload resumes after a restart from the committed chunks")
    func resumeAfterRestart() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteConfiguration(path: directory.file("assets.sqlite"))
        Self.configure(&configuration)
        let expected = ByteGenerator.bytes(300_000, seed: 21)
        let cut = 5 * Self.chunkSize

        let first = try await SQLiteDatabase.open(configuration, migrations: assetMigrations)
        let upload = try await ChunkedAssets(database: first).begin(at: 1)
        try await ChunkedAssets(database: first).upload(upload, pieces: [Array(expected[..<cut])], chunkSize: Self.chunkSize)
        await first.close()                                       // "restart"

        let second = try await SQLiteDatabase.open(configuration, migrations: assetMigrations)
        let assets = ChunkedAssets(database: second)
        let point = try await assets.resumePoint(upload)
        #expect(point == (5, Int64(cut)))
        try await assets.upload(upload, pieces: [Array(expected[cut...])], chunkSize: Self.chunkSize, from: point)
        try await assets.publish(upload, as: "big", length: Int64(expected.count), digest: SHA256.hash(expected))
        #expect(try await assets.read("big", at: 0, count: Int64(expected.count)) == expected)
        await second.close()
    }

    @Test("A wrong digest or length, a gap, or a change after verification publishes nothing")
    func verificationFailures() async throws {
        let expected = ByteGenerator.bytes(100_000, seed: 31)
        try await withAssets { assets, database in
            let upload = try await assets.begin(at: 1)
            try await assets.upload(upload, pieces: [expected], chunkSize: Self.chunkSize)
            var wrong = SHA256.hash(expected)
            wrong[0] ^= 1
            await #expect(throws: AssetError.digestMismatch) {
                try await assets.publish(upload, as: "a", length: Int64(expected.count), digest: wrong)
            }
            await #expect(throws: AssetError.lengthMismatch) {
                try await assets.publish(upload, as: "a", length: Int64(expected.count) - 1, digest: SHA256.hash(expected))
            }
            await #expect(throws: AssetError.outOfOrder) {
                try await assets.append(upload, seq: 9, offset: 0, [1])
            }
            #expect(try await assets.read("a", at: 0, count: 0) == nil)
            let published = try await database.read { (tx) throws(SQLiteError) in
                try tx.scalar("SELECT count(*) FROM assets")
            }
            #expect(published == .integer(0))
            // Chunks can't be rewritten under a verified digest.
            let rewrite = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.execute("UPDATE chunks SET data = x'00' WHERE upload_id = ?", [.integer(upload)])
                }
            }
            #expect(rewrite?.code == .constraint)
            // Publishing twice is refused.
            try await assets.publish(upload, as: "a", length: Int64(expected.count), digest: SHA256.hash(expected))
            await #expect(throws: AssetError.notStaging) {
                try await assets.publish(upload, as: "b", length: Int64(expected.count), digest: SHA256.hash(expected))
            }
        }
    }

    @Test("Abandoned staging is removed with its chunks; fresh staging and published assets stay")
    func abandonedCleanup() async throws {
        let bytes = ByteGenerator.bytes(120_000, seed: 41)
        try await withAssets { assets, database in
            let old = try await assets.begin(at: 10)
            try await assets.upload(old, pieces: [bytes], chunkSize: Self.chunkSize)
            let fresh = try await assets.begin(at: 1_000)
            try await assets.upload(fresh, pieces: [bytes], chunkSize: Self.chunkSize)
            let done = try await assets.begin(at: 5)
            try await assets.upload(done, pieces: [bytes], chunkSize: Self.chunkSize)
            try await assets.publish(done, as: "kept", length: Int64(bytes.count), digest: SHA256.hash(bytes))

            #expect(try await assets.removeAbandoned(before: 500) == 1)
            let remaining = try await database.read { (tx) throws(SQLiteError) in
                try tx.query("SELECT upload_id, count(*) FROM chunks GROUP BY upload_id ORDER BY upload_id").map {
                    (row) throws(SQLiteError) in try row.integer(0)
                }
            }
            #expect(remaining == [fresh, done])
            #expect(try await assets.read("kept", at: 0, count: Int64(bytes.count)) == bytes)
        }
    }

    @Test("A cancelled writer leaves only whole, invisible chunks; the upload resumes")
    func cancelledWriter() async throws {
        let expected = ByteGenerator.bytes(10 * Self.chunkSize, seed: 51)
        try await withAssets { assets, _ in
            let upload = try await assets.begin(at: 1)
            let appended = Signal(), proceed = Signal()
            let writer = Task {
                for seq in 0..<10 {
                    let start = seq * Self.chunkSize
                    let chunk = Array(expected[start..<start + Self.chunkSize])     // producer I/O, outside a transaction
                    try await assets.append(upload, seq: Int64(seq), offset: Int64(start), chunk)
                    if seq == 2 {
                        appended.fire()
                        await proceed.next()
                    }
                }
            }
            await appended.next()
            writer.cancel()
            proceed.fire()
            let result = await writer.result
            guard case .failure(let error) = result else { Issue.record("the writer finished"); return }
            #expect((error as? SQLiteError)?.code == .interrupted)
            #expect(try await assets.read("clip", at: 0, count: 0) == nil)
            let point = try await assets.resumePoint(upload)
            #expect(point == (3, Int64(3 * Self.chunkSize)))                    // whole chunks only
            try await assets.upload(upload, pieces: [Array(expected[Int(point.offset)...])], chunkSize: Self.chunkSize, from: point)
            try await assets.publish(upload, as: "clip", length: Int64(expected.count), digest: SHA256.hash(expected))
            #expect(try await assets.read("clip", at: 0, count: Int64(expected.count)) == expected)
        }
    }

    @Test("A full disk fails one chunk with .full, keeps the committed ones, and the upload resumes")
    func diskFull() async throws {
        let expected = ByteGenerator.bytes(8 * Self.chunkSize, seed: 61)
        try await withAssets { assets, database in
            let upload = try await assets.begin(at: 1)
            try await assets.upload(upload, pieces: [Array(expected[..<(2 * Self.chunkSize)])], chunkSize: Self.chunkSize)
            try await database.write { (tx) throws(SQLiteError) in
                guard case .integer(let pages) = try tx.scalar("PRAGMA page_count") else { return }
                try tx.execute("PRAGMA max_page_count = \(pages + 2)")           // the writer's disk is "full"
            }
            let full = await caught {
                try await assets.append(upload, seq: 2, offset: Int64(2 * Self.chunkSize),
                                        Array(expected[(2 * Self.chunkSize)..<(3 * Self.chunkSize)]))
            }
            #expect(full?.code == .full)
            #expect(try await assets.resumePoint(upload) == (2, Int64(2 * Self.chunkSize)))
            try await database.write { (tx) throws(SQLiteError) in try tx.execute("PRAGMA max_page_count = 1073741823") }
            let point = try await assets.resumePoint(upload)
            try await assets.upload(upload, pieces: [Array(expected[Int(point.offset)...])], chunkSize: Self.chunkSize, from: point)
            try await assets.publish(upload, as: "full", length: Int64(expected.count), digest: SHA256.hash(expected))
            #expect(try await assets.read("full", at: 0, count: Int64(expected.count)) == expected)
        }
    }
}

/// A Sendable one-shot signal for ordering two tasks without sleeping.
final class Signal: Sendable {
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    init() { (stream, continuation) = AsyncStream.makeStream(of: Void.self) }
    func fire() { continuation.yield() }
    func next() async { for await _ in stream { return } }
}
