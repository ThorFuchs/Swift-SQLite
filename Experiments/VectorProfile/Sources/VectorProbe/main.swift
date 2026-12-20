// SPDX-License-Identifier: Apache-2.0
//
// V1 step 1 probe: static, per-connection SQLite-Vector registration on the
// prefixed engine, its isolation, and a small exact/filtered/hybrid reproduction
// with an independent Swift reference. Prints a JSON report; exits 1 on a failed
// check. Usage: VectorProbe [--n 2000] [--dim 64] [--queries 20] [--out report.json]
import CVectorEngine
import Foundation

// MARK: - Arguments and report

var options = ["n": 2000, "dim": 64, "queries": 20]
var outPath: String?
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let flag = arguments.next() {
    guard flag.hasPrefix("--"), let value = arguments.next() else { continue }
    if flag == "--out" { outPath = value } else { options[String(flag.dropFirst(2))] = Int(value) ?? 0 }
}
let n = options["n"]!, dim = options["dim"]!, queryCount = options["queries"]!
let k = 10

var checks: [[String: Any]] = []
var failed = false
func record(_ name: String, _ status: String, _ detail: [String: Any] = [:]) {
    var entry = detail
    entry["check"] = name
    entry["status"] = status
    checks.append(entry)
    if status == "fail" { failed = true }
    print("\(status.uppercased()) \(name) \(detail)")
}
func check(_ name: String, _ condition: Bool, _ detail: [String: Any] = [:]) {
    record(name, condition ? "pass" : "fail", detail)
}
func outcome(_ body: () throws -> Any) -> String {
    do { return "ok: \(try body())" } catch { return "error: \(error)" }
}

let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("vector-profile-\(ProcessInfo.processInfo.processIdentifier)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
func file(_ name: String) -> String { directory.appendingPathComponent(name).path }

// MARK: - Deterministic corpus (SplitMix64, seed 42)

struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) * 2 - 1 }
}
var random = SplitMix64(state: 42)
func normalized(_ v: [Float]) -> [Float] {
    let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return v.map { $0 / norm }
}
func noisy(_ center: [Float], _ amount: Float) -> [Float] {
    normalized(center.map { $0 + amount * random.unit() })
}
func blob(_ v: [Float]) -> [UInt8] { v.withUnsafeBytes { Array($0) } }  // little-endian on all targets here

let topics = 32
let centers = (0..<topics).map { _ in normalized((0..<dim).map { _ in random.unit() }) }
let filler = ["alpha", "beta", "gamma", "delta", "omega", "sigma", "kappa", "lambda"]
struct Document { var id: Int64; var topic: Int; var gold: Bool; var vector: [Float]; var body: String }
let documents: [Document] = (1...n).map { (i: Int) -> Document in
    let topic = Int(random.next() % UInt64(topics))
    let words: [String] = (0..<6).map { _ in filler[Int(random.next() % 8)] }
    return Document(id: Int64(i), topic: topic, gold: i % 97 == 0, vector: noisy(centers[topic], 0.6),
                    body: "topic\(topic) " + words.joined(separator: " "))
}
let queries: [(vector: [Float], topic: Int)] = (0..<queryCount).map { (q: Int) -> (vector: [Float], topic: Int) in
    let topic = q % topics
    return (vector: noisy(centers[topic], 0.6), topic: topic)
}

/// Exact cosine distance ranking in Swift, ties by id: the independent reference.
func exact(_ query: [Float], _ k: Int, where include: (Document) -> Bool = { _ in true }) -> [Int64] {
    var scored: [(id: Int64, distance: Float)] = []
    for doc in documents where include(doc) {
        var dot: Float = 0
        for i in 0..<query.count { dot += doc.vector[i] * query[i] }
        scored.append((id: doc.id, distance: 1 - dot))
    }
    scored.sort { $0.distance != $1.distance ? $0.distance < $1.distance : $0.id < $1.id }
    return scored.prefix(k).map { $0.id }
}

// MARK: - 1. Engine, build and registration scope

let corpusPath = file("corpus.sqlite")
let writer = try Connection(corpusPath)
check("engine.prefixed", engineVersion() == "3.54.1", ["sqlite": engineVersion()])
try writer.registerVector()
let sqlVersion = try writer.text("SELECT vector_version()")
check("vector.version", sqlVersion == "1.2.0" && String(cString: vector_profile_vector_version()) == "1.2.0",
      ["vector_version": sqlVersion ?? "nil", "backend": (try? writer.text("SELECT vector_backend()")) ?? "nil"])
check("vector.reregister_is_noop", (try? writer.registerVector()) != nil)

let schemaTables = try writer.ids("SELECT count(*) FROM sqlite_schema WHERE name = '_sqliteai_vector'")
record("vector.registration_writes_schema", schemaTables == [0] ? "pass" : "observed",
       ["_sqliteai_vector_tables": schemaTables.first ?? 0,
        "note": "sqlite3_vector_init runs CREATE TABLE IF NOT EXISTS _sqliteai_vector on every connection"])

let unregistered = try Connection(corpusPath)
let plainFunction = outcome { try unregistered.text("SELECT vector_version()") ?? "nil" }
let plainModule = outcome { try unregistered.query("SELECT * FROM vector_full_scan('docs', 'emb', x'00', 1)").count }
check("scope.unregistered_connection", plainFunction.contains("no such function") && plainModule.hasPrefix("error"),
      ["function": plainFunction, "module": plainModule])
let loadExtension = outcome { try writer.text("SELECT load_extension('libsqlite_vector')") ?? "nil" }
check("scope.no_load_extension", loadExtension.contains("no such function"), ["load_extension": loadExtension])

// Registration on connections SQLiteSwift would treat as readers or confined sources.
let queryOnly = try Connection(corpusPath)
try queryOnly.execute("PRAGMA query_only = 1")
let queryOnlyExisting = outcome { try queryOnly.registerVector(); return "registered" }
let freshQueryOnly = try Connection(file("fresh-query-only.sqlite"))
try freshQueryOnly.execute("PRAGMA query_only = 1")
let queryOnlyFresh = outcome { try freshQueryOnly.registerVector(); return "registered" }
try Connection(file("fresh-readonly.sqlite")).execute("CREATE TABLE t(x)")
let readOnly = try Connection(file("fresh-readonly.sqlite"), flags: SQLITE_OPEN_READONLY)
let readOnlyFresh = outcome { try readOnly.registerVector(); return "registered" }
record("scope.reader_registration", "observed",
       ["query_only_table_exists": queryOnlyExisting, "query_only_fresh": queryOnlyFresh, "read_only_fresh": readOnlyFresh])

// A co-resident system SQLite keeps its own symbols and gains no vector functions.
#if canImport(Darwin)
let systemPath = "/usr/lib/libsqlite3.dylib"
#else
let systemPath = "libsqlite3.so.0"
#endif
if let system = dlopen(systemPath, RTLD_NOW | RTLD_LOCAL) {
    typealias Version = @convention(c) () -> UnsafePointer<CChar>
    typealias Open = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> Int32
    typealias Exec = @convention(c) (OpaquePointer?, UnsafePointer<CChar>, OpaquePointer?, OpaquePointer?,
                                     UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
    typealias Close = @convention(c) (OpaquePointer?) -> Int32
    let version = String(cString: unsafeBitCast(dlsym(system, "sqlite3_libversion")!, to: Version.self)())
    var db: OpaquePointer?
    _ = unsafeBitCast(dlsym(system, "sqlite3_open")!, to: Open.self)(":memory:", &db)
    let rc = unsafeBitCast(dlsym(system, "sqlite3_exec")!, to: Exec.self)(db, "SELECT vector_version()", nil, nil, nil)
    _ = unsafeBitCast(dlsym(system, "sqlite3_close")!, to: Close.self)(db)
    check("scope.system_sqlite", rc != SQLITE_OK && version != engineVersion(),
          ["system_sqlite": version, "vector_version_rc": Int(rc)])
} else {
    record("scope.system_sqlite", "unmeasured", ["reason": "\(systemPath) not loadable"])
}

// MARK: - 2. Document fixture: relational rows, JSONB metadata, FTS5, embeddings

try writer.execute("""
    CREATE TABLE docs(id INTEGER PRIMARY KEY, body TEXT NOT NULL,
                      meta BLOB NOT NULL CHECK (json_valid(meta, 8)), emb BLOB NOT NULL) STRICT;
    CREATE VIRTUAL TABLE docs_fts USING fts5(body, content='docs', content_rowid='id');
    CREATE TRIGGER docs_ai AFTER INSERT ON docs BEGIN
      INSERT INTO docs_fts(rowid, body) VALUES (new.id, new.body); END;
    CREATE TRIGGER docs_ad AFTER DELETE ON docs BEGIN
      INSERT INTO docs_fts(docs_fts, rowid, body) VALUES ('delete', old.id, old.body); END;
    """)
let setupStart = Date()
try writer.execute("BEGIN")
for doc in documents {
    try writer.query("INSERT INTO docs VALUES (?1, ?2, jsonb(?3), ?4)", [
        .integer(doc.id), .text(doc.body),
        .text(#"{"topic":\#(doc.topic),"tier":"\#(doc.gold ? "gold" : "basic")"}"#), .blob(blob(doc.vector)),
    ])
}
try writer.execute("COMMIT")
try writer.execute("SELECT vector_init('docs', 'emb', 'type=FLOAT32,dimension=\(dim),distance=COSINE')")
let setupSeconds = Date().timeIntervalSince(setupStart)

// MARK: - 3. Exact, filtered and hybrid ranking against the Swift reference

var recallSum = 0.0, latencies: [Double] = []
for q in queries {
    let start = Date()
    let got = try writer.ids("SELECT rowid FROM vector_full_scan('docs', 'emb', ?1, \(k))", [.blob(blob(q.vector))])
    latencies.append(Date().timeIntervalSince(start) * 1000)
    recallSum += Double(Set(got).intersection(exact(q.vector, k)).count) / Double(k)
}
latencies.sort()
let recall = recallSum / Double(queries.count)
check("rank.exact_topk", recall == 1.0, ["recall_at_10": recall,
      "p50_ms": latencies[latencies.count / 2], "p95_ms": latencies[latencies.count * 95 / 100],
      "setup_s": setupSeconds, "rows": n, "dimension": dim])

let gold: (Document) -> Bool = { $0.gold }
var postFilterHits = 0, streamedHits = 0, streamedExact = true
for q in queries {
    let bound = [Value.blob(blob(q.vector))]
    let post = try writer.ids("""
        SELECT d.id FROM vector_full_scan('docs', 'emb', ?1, \(k)) AS v JOIN docs AS d ON d.id = v.rowid
        WHERE d.meta ->> '$.tier' = 'gold'
        """, bound)
    let streamed = try writer.ids("""
        SELECT d.id FROM vector_full_scan('docs', 'emb', ?1) AS v JOIN docs AS d ON d.id = v.rowid
        WHERE d.meta ->> '$.tier' = 'gold' ORDER BY v.distance, d.id LIMIT \(k)
        """, bound)
    postFilterHits += post.count
    streamedHits += streamed.count
    if streamed != exact(q.vector, k, where: gold) { streamedExact = false }
}
check("rank.selective_filter", streamedExact && postFilterHits < streamedHits,
      ["eligible_rows": documents.filter(gold).count, "global_topk_then_filter_hits": postFilterHits,
       "filtered_streaming_hits": streamedHits, "filtered_matches_reference": streamedExact])

/// Reciprocal rank fusion, constant 60, over the best 50 of each list; ties by id.
func fuse(_ lists: [[Int64]]) -> [Int64] {
    var score: [Int64: Double] = [:]
    for list in lists { for (rank, id) in list.enumerated() { score[id, default: 0] += 1.0 / Double(60 + rank + 1) } }
    return score.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(k).map(\.key)
}
var hybridAgrees = true, scopedInScope = true
for q in queries {
    let bound: [Value] = [.blob(blob(q.vector)), .text("topic\(q.topic)")]
    let sqlFused = try writer.ids("""
        WITH lex AS (SELECT rowid AS id, row_number() OVER (ORDER BY bm25(docs_fts), rowid) AS r
                     FROM docs_fts WHERE docs_fts MATCH ?2 ORDER BY bm25(docs_fts), rowid LIMIT 50),
             vec AS (SELECT rowid AS id, row_number() OVER (ORDER BY distance, rowid) AS r
                     FROM vector_full_scan('docs', 'emb', ?1, 50)),
             fused AS (SELECT id, sum(1.0 / (60 + r)) AS score
                       FROM (SELECT id, r FROM lex UNION ALL SELECT id, r FROM vec) GROUP BY id)
        SELECT id FROM fused ORDER BY score DESC, id LIMIT \(k)
        """, bound)
    let lexical = try writer.ids("""
        SELECT rowid FROM docs_fts WHERE docs_fts MATCH ?2 ORDER BY bm25(docs_fts), rowid LIMIT 50
        """, bound)
    if sqlFused != fuse([lexical, exact(q.vector, 50)]) { hybridAgrees = false }

    let scoped = try writer.ids("""
        WITH lex AS (SELECT f.rowid AS id, row_number() OVER (ORDER BY bm25(docs_fts), f.rowid) AS r
                     FROM docs_fts AS f JOIN docs AS d ON d.id = f.rowid
                     WHERE docs_fts MATCH ?2 AND d.meta ->> '$.tier' = 'gold' ORDER BY bm25(docs_fts), f.rowid LIMIT 50),
             vec AS (SELECT d.id, row_number() OVER (ORDER BY v.distance, d.id) AS r
                     FROM vector_full_scan('docs', 'emb', ?1) AS v JOIN docs AS d ON d.id = v.rowid
                     WHERE d.meta ->> '$.tier' = 'gold' ORDER BY v.distance, d.id LIMIT 50),
             fused AS (SELECT id, sum(1.0 / (60 + r)) AS score
                       FROM (SELECT id, r FROM lex UNION ALL SELECT id, r FROM vec) GROUP BY id)
        SELECT id FROM fused ORDER BY score DESC, id LIMIT \(k)
        """, bound)
    if !scoped.allSatisfy({ id in documents[Int(id) - 1].gold }) { scopedInScope = false }
}
check("rank.hybrid_rrf", hybridAgrees, ["fusion": "RRF, constant 60, top 50 per list, ties by id",
      "lexical_reference": "SQLite bm25 order (not reimplemented)", "vector_reference": "Swift exact cosine"])
check("rank.hybrid_scoped", scopedInScope)

// MARK: - 4. Mutation and rollback

try writer.execute("BEGIN")
let probe = noisy(centers[0], 0.01)
try writer.query("INSERT INTO docs VALUES (?1, 'rolled back', jsonb('{\"tier\":\"gold\"}'), ?2)",
                 [.integer(Int64(n + 1)), .blob(blob(probe))])
let insideTransaction = try writer.ids("SELECT rowid FROM vector_full_scan('docs', 'emb', ?1, 1)", [.blob(blob(probe))])
try writer.execute("ROLLBACK")
let afterRollback = try writer.ids("SELECT rowid FROM vector_full_scan('docs', 'emb', ?1, 1)", [.blob(blob(probe))])
check("mutation.rollback", insideTransaction == [Int64(n + 1)] && afterRollback != [Int64(n + 1)],
      ["inside": insideTransaction, "after": afterRollback])
try writer.execute("DELETE FROM docs WHERE id = 1")
let deleted = try writer.ids("SELECT rowid FROM vector_full_scan('docs', 'emb', ?1, 1)", [.blob(blob(documents[0].vector))])
check("mutation.delete", deleted != [1], ["nearest_after_delete": deleted])

// MARK: - 5. Malformed inputs (recorded, not interpreted)

try writer.execute("CREATE TABLE bad(id INTEGER PRIMARY KEY, emb BLOB)")
try writer.execute("SELECT vector_init('bad', 'emb', 'type=FLOAT32,dimension=4,distance=COSINE')")
let rowsIn: [(String, Value)] = [
    ("valid", .blob(blob([1, 0, 0, 0]))), ("short", .blob(blob([1, 0, 0]))), ("long", .blob(blob([1, 0, 0, 0, 0]))),
    ("null", .null), ("nan", .blob(blob([.nan, 0, 0, 0]))), ("infinity", .blob(blob([.infinity, 0, 0, 0]))),
    ("zero_norm", .blob(blob([0, 0, 0, 0]))), ("text", .text("[1,0,0,0]")),
]
var inserts: [String: String] = [:]
for (index, (label, value)) in rowsIn.enumerated() {
    inserts[label] = outcome { try writer.query("INSERT INTO bad VALUES (?1, ?2)", [.integer(Int64(index + 1)), value]); return "stored" }
}
let scanBad = outcome {
    try writer.query("SELECT rowid, distance FROM vector_full_scan('bad', 'emb', ?1, 10)", [.blob(blob([1, 0, 0, 0]))])
        .map { row -> String in
            guard case .integer(let id) = row[0], case .real(let distance) = row[1] else { return "\(row)" }
            return "\(rowsIn[Int(id) - 1].0)=\(distance)"
        }.joined(separator: ", ")
}
let shortQuery = outcome { try writer.query("SELECT rowid FROM vector_full_scan('bad', 'emb', ?1, 10)", [.blob(blob([1, 0, 0]))]).count }
let wrongDimension = outcome { try writer.query("SELECT rowid FROM vector_full_scan('docs', 'emb', ?1, 10)", [.blob(blob([1, 0, 0, 0]))]).count }
let nullQuery = outcome { try writer.query("SELECT rowid FROM vector_full_scan('bad', 'emb', NULL, 10)").count }
record("input.malformed", "observed", ["inserts": inserts, "scan": scanBad, "short_query": shortQuery,
       "dimension_mismatch_query": wrongDimension, "null_query": nullQuery])

// MARK: - Report

let pageSize = try writer.query("PRAGMA page_size").first?.first
let pages = try writer.query("PRAGMA page_count").first?.first
var bytes = 0
if case .integer(let size) = pageSize, case .integer(let count) = pages { bytes = Int(size * count) }
var usage = rusage()
getrusage(0, &usage)  // RUSAGE_SELF
#if canImport(Darwin)
let maxRSS = Int(usage.ru_maxrss)  // bytes
#else
let maxRSS = Int(usage.ru_maxrss) * 1024  // kilobytes
#endif
let report: [String: Any] = [
    "schema": "swift-sqlite.vector-profile", "version": 1,
    "build": ["engine": engineVersion(), "sqlite_vector": "1.2.0", "unsafe_flags": false],
    "corpus": ["rows": n, "dimension": dim, "queries": queryCount, "seed": 42, "database_bytes": bytes],
    "max_rss_bytes": maxRSS,
    "checks": checks,
]
let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
if let outPath { try json.write(to: URL(fileURLWithPath: outPath)) }
print("vector-profile:", String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
exit(failed ? 1 : 0)
