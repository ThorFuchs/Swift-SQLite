// SPDX-License-Identifier: Apache-2.0
// I1 (#72): Swift-SQL builds the integrated fixture's join and time-series report;
// SQLSQLiteAdapter runs them in a caller-owned read. Each result must equal the
// hand-written SQL's raw rows exactly.
import Foundation
import SQL
import SQLSQLiteAdapter
import SQLiteSwift

func column(_ parts: String...) -> SQL.Expression { .column(QualifiedName(parts.map { Identifier($0) })) }

let joinQuery = try Select { column("p", "name"); column("d", "id"); column("d", "title") }
    .from(TableReference(QualifiedName("documents"), alias: Identifier("d")))
    .join(Join(.inner, TableReference(QualifiedName("people"), alias: Identifier("p")),
               constraint: .on(column("p", "id").eq(column("d", "owner")))))
    .where(column("d", "status").eq(Bind(.text("published"))))
    .orderBy([OrderingTerm(.expression(column("p", "name"))), OrderingTerm(.expression(column("d", "id")))])
    .emit(profile: .f2c)
let joinSQL = """
    SELECT p.name, d.id, d.title FROM documents AS d JOIN people AS p ON p.id = d.owner
    WHERE d.status = 'published' ORDER BY p.name, d.id
    """

let day = column("day"), steps = column("steps")
let week = WindowSpec(orderBy: [WindowOrdering(day)],
                      frame: WindowFrame(.rows, start: .preceding(.bind(.integer(6))), end: .currentRow))
let reportQuery = try Select {
    day; steps
    AggregateCall(.sum, steps).over(week)
    SQL.Expression.window(.rank, over: WindowSpec(orderBy: [WindowOrdering(steps, direction: .descending), WindowOrdering(day)]))
}
    .from(TableReference(QualifiedName("measurements")))
    .where(column("person").eq(Bind(.integer(3))))
    .orderBy([OrderingTerm(.expression(day))])
    .emit(profile: .f2c)
let reportSQL = """
    SELECT day, steps, sum(steps) OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW),
           rank() OVER (ORDER BY steps DESC, day)
    FROM measurements WHERE person = 3 ORDER BY day
    """

let scratch = try Scratch("sql-adapter")
defer { scratch.cleanUp() }
let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: scratch.path("store.sqlite")), migrations: consumerMigrations)
try await database.write { (tx) throws(SQLiteError) in try loadSeed(makeSeed(), into: tx) }

var failures = 0
for (name, rendered, handWritten) in [("ordered join", joinQuery, joinSQL), ("time-series report", reportQuery, reportSQL)] {
    let query = SQLiteQuery(rendered)
    let (built, reference) = try await database.read { (tx) throws(SQLiteError) in
        (try query.query(in: tx).map { $0.values }, try tx.queryRaw(handWritten).map { $0.values })
    }
    let ok = !built.isEmpty && built == reference
    if !ok { failures += 1 }
    print("\(ok ? "PASS" : "FAIL") \(name): \(built.count) rows, \(query.bindings.count) bindings")
    print("     \(query.sql)")
}
await database.close()
exit(failures == 0 ? 0 : 1)
