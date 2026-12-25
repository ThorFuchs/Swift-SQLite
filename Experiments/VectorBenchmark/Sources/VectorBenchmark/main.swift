// SPDX-License-Identifier: Apache-2.0

// Usage: VectorBenchmark <directory> <rows> <dimension> [queries]
// Builds one store of clustered vectors and measures exact, filtered and quantized
// search against distances computed in Swift. Prints one JSON object.

import Foundation
import SQLiteSwift
import SQLiteSwiftVector

let arguments = CommandLine.arguments
guard arguments.count >= 4, let rows = Int(arguments[2]), let dimension = Int(arguments[3]), rows >= 1000 else {
    print("usage: VectorBenchmark <directory> <rows, at least 1000> <dimension> [queries]")
    exit(2)
}
let queryCount = arguments.count > 4 ? Int(arguments[4]) ?? 100 : 100
let k = 10
let path = "\(arguments[1])/vector-benchmark-\(getpid()).sqlite"
defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }

/// SplitMix64: every run sees the same vectors.
struct Generator {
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

// Embeddings cluster by topic; uniform random vectors would make every distance alike.
var generator = Generator(state: 66)
let centers = (0..<100).map { _ in (0..<dimension).map { _ in generator.unit() } }
@MainActor func sample() -> [Float] {
    let center = centers[Int(generator.next() % 100)]
    return center.map { $0 + 0.5 * generator.unit() }
}
let vectors = (0..<rows).map { _ in sample() }
let queries = (0..<queryCount).map { _ in sample() }

func norm(_ v: [Float]) -> Float { v.reduce(0) { $0 + $1 * $1 }.squareRoot() }
let norms = vectors.map(norm)

/// The k-th smallest exact cosine distance over the eligible rows, with a float tolerance.
/// A hit counts if it is at most that far away, so equal distances don't look like misses.
func reference(_ query: [Float], _ eligible: (Int) -> Bool) -> (distances: [Float], bound: Float) {
    let own = norm(query)
    let distances = vectors.indices.map { row -> Float in
        guard eligible(row) else { return .infinity }
        var dot: Float = 0
        vectors[row].withUnsafeBufferPointer { a in
            query.withUnsafeBufferPointer { b in for i in 0..<dimension { dot += a[i] * b[i] } }
        }
        return 1 - dot / (own * norms[row])
    }
    return (distances, distances.sorted()[k - 1] + 1e-5)
}

@MainActor func milliseconds(_ body: @MainActor () async throws -> Void) async throws -> Double {
    let start = ContinuousClock.now
    try await body()
    let elapsed = ContinuousClock.now - start
    return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
}
func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }
func percentile(_ values: [Double], _ p: Double) -> Double {
    values.sorted()[min(values.count - 1, Int(Double(values.count) * p))]
}
func peakMiB() -> Double {
    var usage = rusage()
    #if canImport(Darwin)
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / 1_048_576
    #else
    getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
    return Double(usage.ru_maxrss) / 1024
    #endif
}

let column = SQLiteVectorColumn(table: "docs", column: "emb", dimension: dimension, metric: .cosine)
var configuration = SQLiteConfiguration(path: path)
configuration.vectorColumns = [column]
let migrations = [SQLiteMigration(version: 1, name: "docs", sql: """
    CREATE TABLE docs (id INTEGER PRIMARY KEY, tier INTEGER NOT NULL,
        emb BLOB NOT NULL CHECK (typeof(emb) = 'blob' AND length(emb) = \(column.byteCount)));
    CREATE INDEX docs_tier ON docs(tier);
    """)]
var report: [String: Any] = ["rows": rows, "dimension": dimension, "queries": queryCount, "k": k]

var database = try await SQLiteDatabase.open(configuration, migrations: migrations)
let embeddings = try vectors.map { vector throws(SQLiteError) in try SQLiteEmbedding(vector, for: column).sqliteValue }
let peakBefore = peakMiB()  // the benchmark's own vectors are in memory by now
report["insertMs"] = rounded(try await milliseconds {
    try await database.write { tx throws(SQLiteError) in
        for (row, value) in embeddings.enumerated() {
            try tx.execute("INSERT INTO docs VALUES (?, ?, ?)", [.integer(Int64(row)), .integer(Int64(row % 100)), value])
        }
    }
})
report["updateOneRowMs"] = rounded(percentile(try await {
    var times: [Double] = []
    for row in 0..<50 {
        times.append(try await milliseconds {
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("UPDATE docs SET emb = ? WHERE id = ?", [embeddings[row], .integer(Int64(row))])
            }
        })
    }
    return times
}(), 0.5))
_ = try await database.checkpoint(.truncate)
let plainBytes = try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int ?? 0
report["fileMiB"] = rounded(Double(plainBytes) / 1_048_576)
report["vectorMiB"] = rounded(Double(rows * dimension * 4) / 1_048_576)
await database.close()
report["openMs"] = rounded(try await milliseconds {
    database = try await SQLiteDatabase.open(configuration, migrations: migrations)
})

@MainActor func measure(_ sql: String, over queries: [[Float]] = queries, eligible: @escaping (Int) -> Bool = { _ in true }) async throws -> [String: Double] {
    var times: [Double] = [], hits = 0
    for query in queries {
        let value = try SQLiteEmbedding(query, for: column).sqliteValue
        var ids: [Int64] = []
        times.append(try await milliseconds {
            ids = try await database.read { tx throws(SQLiteError) in
                try tx.query(sql, [value]).map { row throws(SQLiteError) in try row.integer(0) }
            }
        })
        let expected = reference(query, eligible)
        hits += ids.count { expected.distances[Int($0)] <= expected.bound }
    }
    return ["recall": rounded(Double(hits) / Double(k * queries.count)),
            "p50Ms": rounded(percentile(times, 0.5)), "p95Ms": rounded(percentile(times, 0.95))]
}

report["exact"] = try await measure(
    "SELECT rowid FROM vector_full_scan('docs', 'emb', ?, \(k)) ORDER BY distance, rowid")
// One row in a hundred is eligible.
report["filteredStream"] = try await measure("""
    SELECT d.id FROM vector_full_scan('docs', 'emb', ?) AS v CROSS JOIN docs AS d ON d.id = v.rowid
    WHERE d.tier = 7 ORDER BY v.distance, d.id LIMIT \(k)
    """, eligible: { $0 % 100 == 7 })
// Two mistakes to avoid: filtering a finished top-k loses results, and a plain JOIN lets
// the planner repeat the scan for each eligible row. A few queries show the second one.
func filterAfterTopK(_ join: String) -> String {
    """
    SELECT d.id FROM vector_full_scan('docs', 'emb', ?, \(k)) AS v \(join) docs AS d ON d.id = v.rowid
    WHERE d.tier = 7 ORDER BY v.distance, d.id
    """
}
report["filterAfterTopK"] = try await measure(filterAfterTopK("CROSS JOIN"), eligible: { $0 % 100 == 7 })
report["filterAfterTopKPlainJoin"] = try await measure(
    filterAfterTopK("JOIN"), over: Array(queries.prefix(3)), eligible: { $0 % 100 == 7 })
report["peakAddedMiB"] = rounded(peakMiB() - peakBefore)

// The quantized index, for comparison only: see Documentation/VectorSearch.md.
report["quantizeMs"] = rounded(try await milliseconds {
    _ = try await database.write { tx throws(SQLiteError) in try tx.query("SELECT vector_quantize('docs', 'emb')").count }
})
_ = try await database.checkpoint(.truncate)
let quantizedBytes = try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int ?? 0
report["quantizedAddedMiB"] = rounded(Double(quantizedBytes - plainBytes) / 1_048_576)
await database.close()
database = try await SQLiteDatabase.open(configuration, migrations: migrations)  // readers load the new scales
report["quantized"] = try await measure(
    "SELECT rowid FROM vector_quantize_scan('docs', 'emb', ?, \(k)) ORDER BY distance, rowid")
let settings = try await database.effectiveSettings()
report["sqlite"] = settings.sqliteVersion
report["sqliteVector"] = SQLiteVectorSearch.extensionVersion ?? "none"
await database.close()
print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self))
