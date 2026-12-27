import SQLiteSwift
import SQLiteSwiftTesting

let migrations = [
    SQLiteMigration(version: 1, name: "tasks", sql: """
        CREATE TABLE tasks (id TEXT PRIMARY KEY, state TEXT NOT NULL)
        """),
]

let kit = SQLiteConformanceKit(migrations: migrations)
for check in SQLiteConformanceKit.Check.allCases {
    let result = await kit.run(check)
    print("\(result.outcome)  \(check)")
}
