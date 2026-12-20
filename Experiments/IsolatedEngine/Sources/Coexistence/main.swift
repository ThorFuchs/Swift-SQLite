// SPDX-License-Identifier: Apache-2.0
//
// P1 (#64) coexistence probe: SQLiteSwift on the prefixed, vendored engine and the
// platform's libsqlite3 in one process. Separate database files only: two SQLite
// libraries must never open the same file, because each keeps its own POSIX lock
// bookkeeping. Prints a JSON report and exits non-zero if a check fails.

import Foundation
import SQLiteSwift
import SQLiteSwiftTesting
import SystemEngine

var checks: [(String, Bool, String)] = []
@MainActor func check(_ name: String, _ ok: Bool, _ evidence: String) { checks.append((name, ok, evidence)) }

let directory = try SQLiteTemporaryDirectory()
let database = try await SQLiteDatabase.open(
    SQLiteConfiguration(path: directory.file("isolated.sqlite")), migrations: [
        SQLiteMigration(version: 1, name: "t", sql: "CREATE TABLE t (x INTEGER NOT NULL) STRICT;"),
    ])
let system = try SystemSQLite(path: directory.file("system.sqlite"))
try system.execute("CREATE TABLE t (x INTEGER NOT NULL)")

// 1. Identity: each engine reports itself, and the isolated one is the vendored source.
let isolated = try await database.effectiveSettings()
let vendoredSourceID = "2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76"
check("isolatedIsVendored", isolated.sqliteSourceID == vendoredSourceID && isolated.sqliteVersion == "3.54.1",
      "isolated \(isolated.sqliteVersion) \(isolated.sqliteSourceID.prefix(19))")
check("systemIsSeparateLibrary", SystemSQLite.sourceID != isolated.sqliteSourceID
        || SystemSQLite.compileOptions.sorted() != isolated.compileOptions.sorted(),
      "system \(SystemSQLite.version) \(SystemSQLite.sourceID.prefix(19))")

// 2. Routing: compile options differ in ways only the right library can report.
let isolatedOmitsLoad = isolated.compileOptions.contains("OMIT_LOAD_EXTENSION")
let systemOmitsLoad = SystemSQLite.compileOptions.contains("OMIT_LOAD_EXTENSION")
check("routingByCompileOptions", isolatedOmitsLoad && isolated.compileOptions.contains("DQS=0"),
      "isolated OMIT_LOAD_EXTENSION=\(isolatedOmitsLoad), system OMIT_LOAD_EXTENSION=\(systemOmitsLoad)")

// 3. Process-wide state is separate: a soft heap limit set on the system library is
//    invisible to the isolated one.
let previous = SystemSQLite.setSoftHeapLimit(12_345_678)
let isolatedLimit = try await database.read { (tx) throws(SQLiteError) in try tx.scalar("PRAGMA soft_heap_limit") }
let systemLimit = try system.scalar("PRAGMA soft_heap_limit")
SystemSQLite.setSoftHeapLimit(previous)
check("separateGlobalState", isolatedLimit == .integer(0) && systemLimit == "12345678",
      "system soft_heap_limit=\(systemLimit ?? "nil"), isolated=\(isolatedLimit.map { "\($0)" } ?? "nil")")

// 4. Independent transactions: the system library commits while an isolated write
//    transaction is open; the isolated one then rolls back.
let committedInside = try await database.writeOrRollback { [system] (tx) throws(SQLiteError) -> SQLiteTransactionOutcome<Bool> in
    try tx.execute("INSERT INTO t VALUES (1)")
    let ok = (try? system.execute("BEGIN; INSERT INTO t VALUES (2); COMMIT;")) != nil
    return .rollback(ok)
}
let isolatedRows = try await database.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM t") }
let systemRows = try system.scalar("SELECT group_concat(x) FROM t")
check("independentTransactions", committedInside && isolatedRows == .integer(0) && systemRows == "2",
      "isolated rows after rollback=\(isolatedRows.map { "\($0)" } ?? "nil"), system rows=\(systemRows ?? "nil")")

// 5. Module visibility follows the library: R*Tree and load_extension.
let systemRTree = (try? system.execute("CREATE VIRTUAL TABLE r USING rtree(id, a, b)")) != nil
var isolatedRTree = true
do {
    try await database.write { (tx) throws(SQLiteError) in try tx.execute("CREATE VIRTUAL TABLE r USING rtree(id, a, b)") }
} catch { isolatedRTree = false }
check("moduleVisibility", !isolatedRTree, "rtree: system=\(systemRTree), isolated=\(isolatedRTree)")
var isolatedLoad = true
do {
    _ = try await database.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT load_extension('none')") }
} catch { isolatedLoad = !error.description.contains("no such function") }
check("extensionLoadingAbsent", !isolatedLoad, "isolated load_extension() function present=\(isolatedLoad)")

// 6. The isolated engine's features through the public Swift surface.
let features = try await database.read { (tx) throws(SQLiteError) in
    try tx.queryOne("SELECT json(jsonb('{\"a\":1}')), (SELECT count(*) FROM pragma_compile_options WHERE compile_options = 'ENABLE_FTS5')")
}
check("jsonbAndFTS5", features?.values == [.text("{\"a\":1}"), .integer(1)], "\(features?.values ?? [])")

await database.close()

#if DEBUG
let configuration = "debug"
#else
let configuration = "release"
#endif
let report: [String: Any] = [
    "schema": "swift-sqlite.isolated-engine-probe", "schemaVersion": 1, "configuration": configuration,
    "isolated": ["version": isolated.sqliteVersion, "sourceID": isolated.sqliteSourceID],
    "system": ["version": SystemSQLite.version, "sourceID": SystemSQLite.sourceID],
    "checks": Dictionary(uniqueKeysWithValues: checks.map { ($0.0, ["pass": $0.1, "evidence": $0.2]) }),
]
let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
print(String(decoding: data, as: UTF8.self))
exit(checks.allSatisfy(\.1) ? 0 : 1)
