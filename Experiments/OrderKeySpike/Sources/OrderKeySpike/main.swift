// SPDX-License-Identifier: Apache-2.0
// Spike: fractional-indexing as SQL functions in the pinned engine. Checks that keys
// sort correctly under BINARY collation in every insertion pattern, measures key
// growth and call cost, and checks the error paths. Exits nonzero on any failure.
import CSpikeEngine
import Foundation

let SQLITE_TRANSIENT = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
var failures = 0
struct SQLFailure: Error { let message: String }
var report: [String: Any] = [:]

func expect(_ name: String, _ ok: Bool) {
    print(ok ? "PASS \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}

precondition(spike_register_order_keys() == SQLITE_OK)
var db: OpaquePointer?
precondition(sqlite3_open(":memory:", &db) == SQLITE_OK)

func exec(_ sql: String) {
    var err: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK { fatalError(String(cString: err!)) }
}

final class Statement {
    let handle: OpaquePointer
    init(_ sql: String) {
        var s: OpaquePointer?
        guard sqlite3_prepare_v3(db, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &s, nil) == SQLITE_OK else {
            fatalError(String(cString: sqlite3_errmsg(db)))
        }
        handle = s!
    }
    deinit { sqlite3_finalize(handle) }
    func bind(_ values: [String?]) {
        sqlite3_reset(handle)
        for (i, v) in values.enumerated() {
            if let v { sqlite3_bind_text(handle, Int32(i + 1), v, Int32(v.utf8.count), SQLITE_TRANSIENT) } else { sqlite3_bind_null(handle, Int32(i + 1)) }
        }
    }
    /// First column of the first row as text; nil for NULL; throws the message on error.
    func text(_ values: [String?]) -> Result<String?, SQLFailure> {
        bind(values)
        let rc = sqlite3_step(handle)
        if rc == SQLITE_ROW {
            let t = sqlite3_column_text(handle, 0).map { String(cString: $0) }
            sqlite3_reset(handle)
            return .success(t)
        }
        let message = String(cString: sqlite3_errmsg(db))
        sqlite3_reset(handle)
        return rc == SQLITE_DONE ? .success(nil) : .failure(SQLFailure(message: message))
    }
    func rows() -> [String] {
        sqlite3_reset(handle)
        var out: [String] = []
        while sqlite3_step(handle) == SQLITE_ROW { out.append(String(cString: sqlite3_column_text(handle, 0))) }
        return out
    }
}

let between = Statement("SELECT order_key_between(?, ?)")
func key(_ a: String?, _ b: String?) -> String {
    switch between.text([a, b]) {
    case .success(let k?): return k
    case .success(nil): fatalError("NULL key")
    case .failure(let m): fatalError("order_key_between(\(a ?? "NULL"), \(b ?? "NULL")): \(m.message)")
    }
}

/// The list in Swift, as the truth: item ids in order. SQLite must reproduce it.
func checkOrder(_ name: String, model: [Int], table: String = "items") -> Bool {
    let stmt = Statement("SELECT id FROM \(table) ORDER BY k")
    let ids = stmt.rows().map { Int($0)! }
    let unique = Statement("SELECT count(DISTINCT k) = count(*) FROM \(table)").rows() == ["1"]
    return ids == model && unique
}

func lengthStats(_ table: String = "items") -> (avg: Double, max: Int) {
    let s = Statement("SELECT avg(length(k)) || ' ' || max(length(k)) FROM \(table)").rows()[0].split(separator: " ")
    return (Double(s[0])!, Int(s[1])!)
}

func time(_ body: () -> Void) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    body()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
}

// No UNIQUE on k: a rebalance assigns all keys in one statement, and SQLite checks
// UNIQUE row by row. checkOrder verifies uniqueness instead.
exec("CREATE TABLE items (id INTEGER PRIMARY KEY, k TEXT NOT NULL) STRICT; CREATE INDEX items_k ON items (k)")
let insert = Statement("INSERT INTO items (id, k) VALUES (?, ?)")
func add(_ id: Int, _ k: String) {
    insert.bind([String(id), k])
    guard sqlite3_step(insert.handle) == SQLITE_DONE else { fatalError(String(cString: sqlite3_errmsg(db))) }
}

// 1. Append and prepend 10,000 each.
do {
    exec("DELETE FROM items")
    var model: [Int] = []
    var last: String? = nil
    for id in 0..<10_000 { let k = key(last, nil); add(id, k); model.append(id); last = k }
    let s1 = lengthStats()
    expect("append-10k-order", checkOrder("append", model: model))
    exec("DELETE FROM items")
    model = []
    var first: String? = nil
    for id in 0..<10_000 { let k = key(nil, first); add(id, k); model.insert(id, at: 0); first = k }
    let s2 = lengthStats()
    expect("prepend-10k-order", checkOrder("prepend", model: model))
    report["append10k"] = ["avgLength": s1.avg, "maxLength": s1.max]
    report["prepend10k"] = ["avgLength": s2.avg, "maxLength": s2.max]
    print("append 10k: avg \(s1.avg) max \(s1.max); prepend 10k: avg \(s2.avg) max \(s2.max)")
}

// 2. Worst case: always insert right after the first item (same left neighbour).
// Keys grow by about one character per six inserts; the binding caps keys at 1024
// bytes, so the list is rebalanced in one statement before it gets there.
do {
    exec("DELETE FROM items")
    let a = key(nil, nil), b = key(a, nil)
    add(0, a); add(1, b)
    var model = [0, 1]
    var right = b
    var growth: [Int: Int] = [:]
    for id in 2..<5_002 {
        let k = key(a, right); add(id, k); model.insert(id, at: 1); right = k
        if [100, 1_000, 5_000].contains(id - 1) { growth[id - 1] = k.utf8.count }
    }
    expect("same-gap-5k-order", checkOrder("gap", model: model))
    // The cap: one more step past 1024 bytes is refused, not silently accepted.
    var long = right
    var refusal = ""
    for _ in 1...2_000 {
        switch between.text([a, long]) {
        case .success(let k?): long = k
        case .failure(let f): refusal = f.message
        case .success(nil): refusal = "NULL"
        }
        if !refusal.isEmpty { break }
    }
    expect("cap-refuses-long-keys", refusal == "order key too long; rebalance the list" && long.utf8.count <= 1024)
    // Rebalance: fresh evenly spaced keys for the whole list, in rank order, one statement.
    let seconds = time {
        exec("""
            UPDATE items SET k = fresh.k FROM (
              SELECT ranked.id, keys.value AS k
              FROM (SELECT id, row_number() OVER (ORDER BY k) - 1 AS r FROM items) AS ranked
              JOIN json_each(order_keys_between(NULL, NULL, (SELECT count(*) FROM items))) AS keys ON keys.key = ranked.r
            ) AS fresh WHERE items.id = fresh.id
            """)
    }
    let after = lengthStats()
    expect("rebalance-keeps-order", checkOrder("rebalance", model: model))
    report["sameGapKeyLength"] = growth.reduce(into: [String: Int]()) { $0[String($1.key)] = $1.value }
    report["rebalance5k"] = ["maxLengthAfter": after.max, "milliseconds": seconds * 1000]
    print("same gap: key length after 100/1000/5000 inserts: \(growth[100]!) / \(growth[1_000]!) / \(growth[5_000]!); rebalance of 5,002 rows: max length \(after.max), \(String(format: "%.1f", seconds * 1000)) ms")
}

// 3. 1,000 items, 100,000 random moves, checked every 1,000 moves.
do {
    exec("DELETE FROM items")
    var rng = SystemRandomNumberGenerator()
    var model: [Int] = []
    var keys: [Int: String] = [:]
    var last: String? = nil
    for id in 0..<1_000 { let k = key(last, nil); add(id, k); model.append(id); keys[id] = k; last = k }
    let update = Statement("UPDATE items SET k = ? WHERE id = ?")
    var ok = true
    let seconds = time {
        for move in 1...100_000 {
            let from = Int.random(in: 0..<model.count, using: &rng)
            let id = model.remove(at: from)
            let to = Int.random(in: 0...model.count, using: &rng)
            let left = to > 0 ? keys[model[to - 1]] : nil
            let right = to < model.count ? keys[model[to]] : nil
            let k = key(left, right)
            update.bind([k, String(id)])
            guard sqlite3_step(update.handle) == SQLITE_DONE else { fatalError(String(cString: sqlite3_errmsg(db))) }
            model.insert(id, at: to); keys[id] = k
            if move % 1_000 == 0 && !checkOrder("moves", model: model) { ok = false; break }
        }
    }
    let s = lengthStats()
    expect("random-moves-100k-order", ok)
    report["randomMoves100k"] = ["avgLength": s.avg, "maxLength": s.max, "secondsIncludingChecks": seconds]
    print("100k random moves on 1k items: avg length \(s.avg), max \(s.max), \(String(format: "%.2f", seconds)) s incl. checks")
}

// 4. Bulk keys as JSON, used directly from SQL.
do {
    exec("CREATE TABLE bulk (id INTEGER PRIMARY KEY, k TEXT NOT NULL) STRICT")
    exec("INSERT INTO bulk (id, k) SELECT key, value FROM json_each(order_keys_between(NULL, NULL, 10000))")
    let sorted = Statement("SELECT group_concat(id, ',') = (SELECT group_concat(id, ',') FROM (SELECT id FROM bulk ORDER BY id)) FROM (SELECT id FROM bulk ORDER BY k)").rows() == ["1"]
    let count = Statement("SELECT count(DISTINCT k) FROM bulk").rows() == ["10000"]
    let s = lengthStats("bulk")
    expect("bulk-10k-json-order", sorted && count)
    report["bulk10k"] = ["avgLength": s.avg, "maxLength": s.max]
    // Insert between two neighbours entirely in SQL, in one statement.
    exec("""
        INSERT INTO items (id, k) SELECT 999999, order_key_between(
          (SELECT k FROM items ORDER BY k LIMIT 1 OFFSET 9),
          (SELECT k FROM items ORDER BY k LIMIT 1 OFFSET 10))
        """)
    let pos = Statement("SELECT count(*) FROM items WHERE k < (SELECT k FROM items WHERE id = 999999)").rows()
    expect("pure-sql-insert-between", pos == ["10"])
}

// 5. Error paths.
do {
    func fails(_ a: String?, _ b: String?) -> String? {
        if case .failure(let m) = between.text([a, b]) { return m.message }
        return nil
    }
    let k0 = key(nil, nil), k1 = key(k0, nil)
    expect("error-a-ge-b", fails(k1, k0) == "a >= b")
    expect("error-equal", fails(k0, k0) == "a >= b")
    expect("error-invalid", fails("not a key", nil) == "invalid order key")
    expect("error-trailing-zero", fails("a10", nil) == "invalid order key")
    // The library alone over-reads on this one (see Fuzz/fuzz.c); the binding refuses it.
    expect("error-unknown-digit", fails(nil, "b0!") == "invalid order key")
    expect("error-embedded-nul", fails("a0\u{0}x", nil) == "invalid order key")
    expect("error-too-long", fails("a0" + String(repeating: "V", count: 1100), nil) == "invalid order key")
    let nonText = Statement("SELECT order_key_between(42, NULL)").text([])
    if case .failure(let m) = nonText { expect("error-non-text", m.message == "order key must be TEXT or NULL") } else { expect("error-non-text", false) }
    let n0 = Statement("SELECT order_keys_between(NULL, NULL, 0)").text([])
    if case .failure = n0 { expect("error-n-zero", true) } else { expect("error-n-zero", false) }
    let valid = Statement("SELECT order_key_valid('a0'), order_key_valid('a10'), order_key_valid(''), order_key_valid(NULL), order_key_valid('b0!')")
    sqlite3_step(valid.handle)
    let v = (0..<5).map { sqlite3_column_int(valid.handle, $0) }
    expect("valid", v == [1, 0, 0, 0, 0])
    let det = Statement("SELECT order_key_between('a0', 'a1') = order_key_between('a0', 'a1')").rows()
    expect("deterministic", det == ["1"])
    // Usable where SQLite demands deterministic functions: an index on an expression and a CHECK.
    exec("CREATE TABLE guarded (k TEXT NOT NULL CHECK (order_key_valid(k))) STRICT")
    var err: UnsafeMutablePointer<CChar>?
    let bad = sqlite3_exec(db, "INSERT INTO guarded VALUES ('a10')", nil, nil, &err)
    sqlite3_free(err)
    expect("check-constraint", bad == SQLITE_CONSTRAINT)
}

// 6. Call cost.
do {
    var a = key(nil, nil), b = key(a, nil)
    let n = 200_000
    let seconds = time {
        for i in 0..<n { let k = key(a, b); if i % 2 == 0 { a = k } else { b = k }; if k.utf8.count > 40 { a = key(nil, nil); b = key(a, nil) } }
    }
    let usPerCall = seconds / Double(n) * 1e6
    report["microsecondsPerCallIncludingSwiftBinding"] = usPerCall
    print(String(format: "order_key_between through SQLite: %.2f µs per call", usPerCall))
}

report["sqlite"] = String(cString: sqlite3_libversion())
report["failures"] = failures
#if arch(x86_64)
report["platform"] = "\(ProcessInfo.processInfo.operatingSystemVersionString) x86_64"
#else
report["platform"] = "\(ProcessInfo.processInfo.operatingSystemVersionString) arm64"
#endif
if let i = CommandLine.arguments.firstIndex(of: "--out"), i + 1 < CommandLine.arguments.count {
    let data = try! JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    try! data.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
