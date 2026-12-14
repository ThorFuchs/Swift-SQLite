// SPDX-License-Identifier: Apache-2.0
//
// Vector spike: the same corpus and queries against
//   - an exact scan in Swift (ground truth),
//   - a Swift SQL function (works on any engine, also Apple's system SQLite),
//   - sqlite-vec (vec0 virtual table, float32, brute force),
//   - SQLite-Vector (full scan float32; quantized scans int8 and TurboQuant 4 bit),
// plus a hybrid FTS5 + vector query with reciprocal rank fusion.
//
// Usage: VectorSpike [--n 10000] [--dim 384] [--queries 100] [--k 10] [--out results.json]

import CSpikeEngine
import Foundation

// MARK: Arguments

var options: [String: String] = [:]
do {
    var iterator = CommandLine.arguments.dropFirst().makeIterator()
    while let key = iterator.next() {
        guard key.hasPrefix("--"), let value = iterator.next() else { fatalError("bad argument \(key)") }
        options[String(key.dropFirst(2))] = value
    }
}
let count = Int(options["n"] ?? "10000")!
let dimension = Int(options["dim"] ?? "384")!
let queryCount = Int(options["queries"] ?? "100")!
let k = Int(options["k"] ?? "10")!
let outputPath = options["out"]

// MARK: Deterministic data

/// SplitMix64: reproducible across platforms.
struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    /// Box-Muller normal sample.
    mutating func normal() -> Float {
        let u1 = max(unit(), 1e-7), u2 = unit()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

func normalize(_ v: inout [Float]) {
    var sum: Float = 0
    for x in v { sum += x * x }
    let inverse = 1 / max(sum.squareRoot(), 1e-12)
    for i in v.indices { v[i] *= inverse }
}

// Clustered corpus: 64 topics; each document is its topic centre plus noise, and its
// text uses words of its topic, so full text and vectors agree loosely.
let topicCount = 64
var random = Random(state: 42)
var centres: [[Float]] = (0..<topicCount).map { _ in
    var c = (0..<dimension).map { _ in random.normal() }
    normalize(&c)
    return c
}
let vocabulary: [[String]] = (0..<topicCount).map { t in (0..<12).map { "t\(t)w\($0)" } }
var vectors: [[Float]] = []
var topics: [Int] = []
var bodies: [String] = []
vectors.reserveCapacity(count)
for _ in 0..<count {
    let topic = Int(random.next() % UInt64(topicCount))
    var v = centres[topic].map { $0 + 0.35 * random.normal() / Float(dimension).squareRoot() * 4 }
    normalize(&v)
    vectors.append(v)
    topics.append(topic)
    let words = (0..<8).map { _ in vocabulary[topic][Int(random.next() % 12)] }
    let noise = (0..<4).map { _ in vocabulary[Int(random.next() % UInt64(topicCount))][Int(random.next() % 12)] }
    bodies.append((words + noise).joined(separator: " "))
}
// Queries: perturbed copies of random corpus vectors.
var queries: [[Float]] = []
var queryWords: [String] = []
for _ in 0..<queryCount {
    let source = Int(random.next() % UInt64(count))
    var q = vectors[source].map { $0 + 0.2 * random.normal() / Float(dimension).squareRoot() * 4 }
    normalize(&q)
    queries.append(q)
    queryWords.append(vocabulary[topics[source]][Int(random.next() % 12)])
}

// MARK: Exact ground truth

@inline(__always)
func dot(_ a: UnsafeBufferPointer<Float>, _ b: UnsafeBufferPointer<Float>) -> Float {
    var s0: SIMD8<Float> = .zero, s1: SIMD8<Float> = .zero
    var i = 0
    let n = a.count
    while i + 16 <= n {
        s0 += SIMD8(a[i..<i + 8]) * SIMD8(b[i..<i + 8])
        s1 += SIMD8(a[i + 8..<i + 16]) * SIMD8(b[i + 8..<i + 16])
        i += 16
    }
    var sum = (s0 + s1).sum()
    while i < n { sum += a[i] * b[i]; i += 1 }
    return sum
}

let flat: [Float] = vectors.flatMap { $0 }
func exactTopK(_ query: [Float]) -> [Int64] {
    var scored: [(Float, Int64)] = []
    scored.reserveCapacity(count)
    flat.withUnsafeBufferPointer { all in
        query.withUnsafeBufferPointer { q in
            for row in 0..<count {
                let v = UnsafeBufferPointer(rebasing: all[(row * dimension)..<((row + 1) * dimension)])
                scored.append((1 - dot(v, q), Int64(row + 1)))
            }
        }
    }
    // Ties broken by rowid, so the reference is deterministic.
    scored.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
    return scored.prefix(k).map(\.1)
}

let clock = ContinuousClock()
let truthStart = clock.now
let truth = queries.map(exactTopK)
let truthDuration = clock.now - truthStart

// MARK: SQLite helpers

func check(_ rc: Int32, _ db: OpaquePointer?, _ what: String) {
    guard rc == SQLITE_OK || rc == SQLITE_DONE || rc == SQLITE_ROW else {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "?"
        fatalError("\(what): \(rc) \(message)")
    }
}

func exec(_ db: OpaquePointer, _ sql: String) {
    var error: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &error)
    if rc != SQLITE_OK { fatalError("\(sql): \(error.map { String(cString: $0) } ?? "")") }
}

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Statement {
    let handle: OpaquePointer
    let db: OpaquePointer
    init(_ db: OpaquePointer, _ sql: String) {
        var s: OpaquePointer?
        check(sqlite3_prepare_v2(db, sql, -1, &s, nil), db, sql)
        handle = s!
        self.db = db
    }
    deinit { sqlite3_finalize(handle) }
    func reset() { sqlite3_reset(handle); sqlite3_clear_bindings(handle) }
    func bind(_ index: Int32, _ v: [Float]) {
        v.withUnsafeBytes { raw in
            check(sqlite3_bind_blob(handle, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT), db, "bind")
        }
    }
    func bind(_ index: Int32, _ v: Int64) { check(sqlite3_bind_int64(handle, index, v), db, "bind") }
    func bind(_ index: Int32, _ v: String) { check(sqlite3_bind_text(handle, index, v, -1, SQLITE_TRANSIENT), db, "bind") }
    func step() -> Bool {
        let rc = sqlite3_step(handle)
        check(rc, db, "step")
        return rc == SQLITE_ROW
    }
    func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }
    func run() { while step() {} }
}

func fileSize(_ db: OpaquePointer) -> Int64 {
    let s = Statement(db, "SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()")
    _ = s.step()
    return s.int64(0)
}

// MARK: Swift SQL function baseline

/// cosine distance between two float32 BLOBs, registered as `swift_cosine(a, b)`.
let swiftCosine: @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?) -> Void = { context, _, arguments in
    guard let arguments, let a = sqlite3_value_blob(arguments[0]), let b = sqlite3_value_blob(arguments[1]) else {
        sqlite3_result_null(context)
        return
    }
    let bytes = Int(sqlite3_value_bytes(arguments[0]))
    guard bytes == Int(sqlite3_value_bytes(arguments[1])) else {
        sqlite3_result_error(context, "dimension mismatch", -1)
        return
    }
    let n = bytes / MemoryLayout<Float>.size
    let pa = UnsafeBufferPointer(start: a.assumingMemoryBound(to: Float.self), count: n)
    let pb = UnsafeBufferPointer(start: b.assumingMemoryBound(to: Float.self), count: n)
    sqlite3_result_double(context, Double(1 - dot(pa, pb)))  // vectors are unit length
}

// MARK: Run

struct Result: Codable {
    var engine: String
    var setupSeconds: Double
    var fileBytes: Int64
    var p50Milliseconds: Double
    var p95Milliseconds: Double
    var recallAt10: Double
}

func percentile(_ values: [Duration], _ p: Double) -> Double {
    let sorted = values.sorted()
    let index = min(sorted.count - 1, Int(Double(sorted.count - 1) * p + 0.5))
    let c = sorted[index].components
    return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
}

func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }

check(spike_register_extensions(), nil, "register extensions")
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vector-spike-\(getpid())")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }

func open(_ name: String) -> OpaquePointer {
    var db: OpaquePointer?
    check(sqlite3_open_v2(directory.appendingPathComponent(name).path, &db,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), db, "open")
    exec(db!, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;")
    return db!
}

/// The base table every engine shares: documents with text and a float32 embedding.
func loadBase(_ db: OpaquePointer) {
    exec(db, """
        CREATE TABLE docs (id INTEGER PRIMARY KEY, topic INTEGER NOT NULL, body TEXT NOT NULL, emb BLOB NOT NULL);
        CREATE VIRTUAL TABLE docs_fts USING fts5(body, content='docs', content_rowid='id');
        """)
    exec(db, "BEGIN")
    let insert = Statement(db, "INSERT INTO docs (id, topic, body, emb) VALUES (?, ?, ?, ?)")
    for row in 0..<count {
        insert.reset()
        insert.bind(1, Int64(row + 1)); insert.bind(2, Int64(topics[row])); insert.bind(3, bodies[row]); insert.bind(4, vectors[row])
        insert.run()
    }
    exec(db, "INSERT INTO docs_fts (rowid, body) SELECT id, body FROM docs")
    exec(db, "COMMIT")
}

func measure(_ engine: String, db: OpaquePointer, setup: Duration, baseBytes: Int64, query: (Int) -> [Int64]) -> Result {
    _ = query(0)  // warm up caches and statement
    var durations: [Duration] = []
    var hits = 0
    for index in 0..<queryCount {
        let start = clock.now
        let ids = query(index)
        durations.append(clock.now - start)
        hits += Set(ids).intersection(truth[index]).count
    }
    let result = Result(
        engine: engine, setupSeconds: seconds(setup), fileBytes: fileSize(db) - baseBytes,
        p50Milliseconds: percentile(durations, 0.5), p95Milliseconds: percentile(durations, 0.95),
        recallAt10: Double(hits) / Double(queryCount * k))
    print(String(format: "%-42@ setup %7.2f s  +%8.1f MiB  p50 %8.2f ms  p95 %8.2f ms  recall@%d %.3f",
                 engine as NSString, result.setupSeconds, Double(result.fileBytes) / 1_048_576,
                 result.p50Milliseconds, result.p95Milliseconds, k, result.recallAt10))
    return result
}

print("VectorSpike: n=\(count) dim=\(dimension) queries=\(queryCount) k=\(k)")
print("SQLite \(String(cString: sqlite3_libversion())), sqlite-vec \(String(cString: spike_sqlite_vec_version())), SQLite-Vector \(String(cString: spike_sqlite_vector_version()))")
print(String(format: "Exact Swift scan (ground truth): %.2f ms per query", seconds(truthDuration) * 1000 / Double(queryCount)))

var results: [Result] = []
let db = open("spike.sqlite")
let baseStart = clock.now
loadBase(db)
let baseDuration = clock.now - baseStart
let baseBytes = fileSize(db)
print(String(format: "Base table + FTS5: %.2f s, %.1f MiB", seconds(baseDuration), Double(baseBytes) / 1_048_576))

// 1. Swift SQL function over the base table (no extension, any engine).
check(sqlite3_create_function_v2(db, "swift_cosine", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, swiftCosine, nil, nil, nil),
      db, "create function")
do {
    let s = Statement(db, "SELECT id FROM docs ORDER BY swift_cosine(emb, ?1), id LIMIT \(k)")
    results.append(measure("Swift function (exact scan)", db: db, setup: .zero, baseBytes: baseBytes) { i in
        s.reset(); s.bind(1, queries[i])
        var ids: [Int64] = []
        while s.step() { ids.append(s.int64(0)) }
        return ids
    })
}

// 2. sqlite-vec: vec0 virtual table, float32, cosine.
do {
    var before = fileSize(db)
    let start = clock.now
    exec(db, "CREATE VIRTUAL TABLE vec_docs USING vec0(embedding float[\(dimension)] distance_metric=cosine)")
    exec(db, "INSERT INTO vec_docs (rowid, embedding) SELECT id, emb FROM docs")
    let setup = clock.now - start
    let s = Statement(db, "SELECT rowid FROM vec_docs WHERE embedding MATCH ?1 AND k = \(k) ORDER BY distance")
    results.append(measure("sqlite-vec vec0 float32", db: db, setup: setup, baseBytes: before) { i in
        s.reset(); s.bind(1, queries[i])
        var ids: [Int64] = []
        while s.step() { ids.append(s.int64(0)) }
        return ids
    })
    // int8, scaled for unit vectors, brute force.
    before = fileSize(db)
    var start8 = clock.now
    exec(db, "CREATE VIRTUAL TABLE vec_docs_i8 USING vec0(embedding int8[\(dimension)] distance_metric=cosine)")
    exec(db, "INSERT INTO vec_docs_i8 (rowid, embedding) SELECT id, vec_quantize_int8(emb, 'unit') FROM docs")
    var setup8 = clock.now - start8
    let s8 = Statement(db, "SELECT rowid FROM vec_docs_i8 WHERE embedding MATCH vec_quantize_int8(?1, 'unit') AND k = \(k) ORDER BY distance")
    results.append(measure("sqlite-vec vec0 int8", db: db, setup: setup8, baseBytes: before) { i in
        s8.reset(); s8.bind(1, queries[i])
        var ids: [Int64] = []
        while s8.step() { ids.append(s8.int64(0)) }
        return ids
    })
    // Binary quantization with a float32 rescore of the 10·k best (the pattern sqlite-vec documents).
    before = fileSize(db)
    start8 = clock.now
    exec(db, "CREATE VIRTUAL TABLE vec_docs_bit USING vec0(embedding bit[\(dimension)])")
    exec(db, "INSERT INTO vec_docs_bit (rowid, embedding) SELECT id, vec_quantize_binary(emb) FROM docs")
    setup8 = clock.now - start8
    let sb = Statement(db, """
        WITH candidates AS (
          SELECT rowid FROM vec_docs_bit WHERE embedding MATCH vec_quantize_binary(?1) AND k = \(10 * k))
        SELECT docs.id FROM candidates JOIN docs ON docs.id = candidates.rowid
        ORDER BY vec_distance_cosine(docs.emb, ?1), docs.id LIMIT \(k)
        """)
    results.append(measure("sqlite-vec bit + float32 rescore", db: db, setup: setup8, baseBytes: before) { i in
        sb.reset(); sb.bind(1, queries[i])
        var ids: [Int64] = []
        while sb.step() { ids.append(sb.int64(0)) }
        return ids
    })
}

// 3. SQLite-Vector on the base table: exact full scan, then quantized scans.
exec(db, "SELECT vector_init('docs', 'emb', 'dimension=\(dimension),type=FLOAT32,distance=COSINE,normalized=1')")
do {
    let s = Statement(db, "SELECT rowid FROM vector_full_scan('docs', 'emb', ?1, \(k))")
    results.append(measure("SQLite-Vector full scan float32", db: db, setup: .zero, baseBytes: fileSize(db)) { i in
        s.reset(); s.bind(1, queries[i])
        var ids: [Int64] = []
        while s.step() { ids.append(s.int64(0)) }
        return ids
    })
}
for (label, quantize) in [("int8", "qtype=INT8"), ("TurboQuant 4 bit", "qtype=TURBO,qbits=4")] {
    let before = fileSize(db)
    let start = clock.now
    exec(db, "SELECT vector_quantize('docs', 'emb', '\(quantize)')")
    exec(db, "SELECT vector_quantize_preload('docs', 'emb')")
    let setup = clock.now - start
    let s = Statement(db, "SELECT rowid FROM vector_quantize_scan('docs', 'emb', ?1, \(k))")
    results.append(measure("SQLite-Vector quantized \(label)", db: db, setup: setup, baseBytes: before) { i in
        s.reset(); s.bind(1, queries[i])
        var ids: [Int64] = []
        while s.step() { ids.append(s.int64(0)) }
        return ids
    })
}

// 4. Hybrid: FTS5 bm25 and vector KNN fused with reciprocal rank fusion, one statement each.
func hybrid(_ name: String, vectorCTE: String) {
    let sql = """
        WITH text AS (
          SELECT rowid AS id, row_number() OVER (ORDER BY bm25(docs_fts)) AS r
          FROM docs_fts WHERE docs_fts MATCH ?2 ORDER BY bm25(docs_fts) LIMIT 50),
        sem AS (\(vectorCTE))
        SELECT id, sum(1.0 / (60 + r)) AS score
        FROM (SELECT id, r FROM text UNION ALL SELECT id, r FROM sem)
        GROUP BY id ORDER BY score DESC, id LIMIT \(k)
        """
    let s = Statement(db, sql)
    var durations: [Duration] = []
    var topicHits = 0
    for i in 0..<queryCount {
        let start = clock.now
        s.reset(); s.bind(1, queries[i]); s.bind(2, queryWords[i])
        var ids: [Int64] = []
        while s.step() { ids.append(s.int64(0)) }
        durations.append(clock.now - start)
        let wanted = topics[Int(truth[i][0]) - 1]
        topicHits += ids.filter { topics[Int($0) - 1] == wanted }.count
    }
    print(String(format: "Hybrid %-27@ p50 %8.2f ms  p95 %8.2f ms  same-topic@%d %.3f",
                 name as NSString, percentile(durations, 0.5), percentile(durations, 0.95), k,
                 Double(topicHits) / Double(queryCount * k)))
}
hybrid("FTS5 + sqlite-vec", vectorCTE: """
    SELECT rowid AS id, row_number() OVER (ORDER BY distance) AS r
    FROM vec_docs WHERE embedding MATCH ?1 AND k = 50
    """)
hybrid("FTS5 + SQLite-Vector 4 bit", vectorCTE: """
    SELECT rowid AS id, row_number() OVER (ORDER BY distance) AS r
    FROM vector_quantize_scan('docs', 'emb', ?1, 50)
    """)

sqlite3_close_v2(db)

if let outputPath {
    struct Report: Codable {
        var count, dimension, queries, k: Int
        var platform: String
        var exactSwiftMillisecondsPerQuery: Double
        var results: [Result]
    }
    #if os(macOS)
    let platform = "macOS"
    #else
    let platform = "Linux"
    #endif
    #if arch(arm64)
    let architecture = "arm64"
    #else
    let architecture = "x86_64"
    #endif
    let report = Report(count: count, dimension: dimension, queries: queryCount, k: k,
                        platform: "\(platform) \(architecture)",
                        exactSwiftMillisecondsPerQuery: seconds(truthDuration) * 1000 / Double(queryCount),
                        results: results)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(report).write(to: URL(fileURLWithPath: outputPath))
}
