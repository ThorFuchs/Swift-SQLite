// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import Testing

extension Tag {
    /// Several tasks or connections at once: pools, waiters, cancellation.
    @Tag static var concurrency: Self
    /// What is committed and synced, and what an unknown commit outcome means.
    @Tag static var durability: Self
    /// Deadlines, instruction budgets, row and byte limits.
    @Tag static var limits: Self
    /// Read-only sources, confinement and sealed files.
    @Tag static var source: Self
    /// The conformance kit, run against several configurations.
    @Tag static var conformance: Self
    /// Examples from the documentation, run as written.
    @Tag static var documentation: Self
}

/// Runs `operation` and returns the SQLiteError it threw, or `nil`.
func caught<T>(_ operation: () async throws -> T) async -> SQLiteError? {
    do {
        _ = try await operation()
        return nil
    } catch let error as SQLiteError {
        return error
    } catch {
        Issue.record("unexpected non-SQLite error: \(error)")
        return nil
    }
}

/// A small sample schema used across suites.
let sampleMigrations: [SQLiteMigration] = [
    SQLiteMigration(version: 1, name: "items", sql: """
        CREATE TABLE items (
            id INTEGER PRIMARY KEY,
            name TEXT NOT NULL UNIQUE,
            version INTEGER NOT NULL DEFAULT 1,
            payload BLOB,
            expires_at INTEGER
        );
        """),
    SQLiteMigration(version: 2, name: "tags") { (tx) throws(SQLiteError) in
        try tx.execute("CREATE TABLE tags (item_id INTEGER NOT NULL REFERENCES items(id), tag TEXT NOT NULL)")
    },
    SQLiteMigration(version: 3, name: "index", sql: "CREATE INDEX tags_by_item ON tags(item_id);"),
]

/// Opens a database in a fresh temporary directory, runs `body`, then closes it.
func withDatabase<T>(
    migrations: [SQLiteMigration] = sampleMigrations,
    configure: (inout SQLiteConfiguration) -> Void = { _ in },
    _ body: (SQLiteDatabase, SQLiteTemporaryDirectory) async throws -> T
) async throws -> T {
    let directory = try SQLiteTemporaryDirectory()
    var configuration = SQLiteConfiguration(path: directory.file("test.sqlite"))
    configure(&configuration)
    let database = try await SQLiteDatabase.open(configuration, migrations: migrations)
    do {
        let result = try await body(database, directory)
        await database.close()
        return result
    } catch {
        await database.close()
        throw error
    }
}

/// Waits until `condition` holds, or `timeout` passes: a barrier on observable state
/// in place of a fixed sleep. Returns whether the condition held.
func eventually(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}

/// The code of an error, or `nil`.
func code(_ error: SQLiteError?) -> SQLiteError.Code? { error?.code }

/// The SQLite details of an error if it has the given code.
func details(_ error: SQLiteError?, _ expected: SQLiteError.Code) -> SQLiteErrorDetails? {
    guard let error, error.code == expected else { return nil }
    return error.details
}
