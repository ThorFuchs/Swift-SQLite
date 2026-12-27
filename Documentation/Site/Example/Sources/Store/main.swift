import Foundation
import SQLiteSwift

let path = FileManager.default.temporaryDirectory
    .appending(path: "\(UUID()).sqlite").path

// Each migration runs once, in a transaction of its own.
let configuration = SQLiteConfiguration(path: path)
let database = try await SQLiteDatabase.open(configuration, migrations: [
    SQLiteMigration(version: 1, name: "tasks", sql: """
        CREATE TABLE tasks (
            id TEXT PRIMARY KEY,
            version INTEGER NOT NULL DEFAULT 1,
            state TEXT NOT NULL)
        """),
])

// Returns after COMMIT. If the closure throws, nothing was written.
try await database.write { tx throws(SQLiteError) in
    try tx.execute("INSERT INTO tasks (id, state) VALUES (?, ?)",
                   ["import", "waiting"])
}

// Two workers read version 1 and both want the task.
for worker in ["first", "second"] {
    let result = try await database.write { tx throws(SQLiteError) in
        try tx.compareAndSet(
            table: "tasks", id: "import", expectedVersion: 1,
            assignments: [SQLiteAssignment("state", "working")])
    }
    print("\(worker) worker: \(result)")
}

// A time limit covers the wait, the locks and the work.
let limits = SQLiteOperationLimits(timeout: .milliseconds(50))
do {
    _ = try await database.read(limits: limits) { tx throws(SQLiteError) in
        try tx.query("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n)
            SELECT count(*) FROM n
            """)
    }
} catch {
    print("endless query: \(error.code)")
}

await database.close()
