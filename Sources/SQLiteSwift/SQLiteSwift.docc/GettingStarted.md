# Getting Started

Open a database, define its schema with migrations, then read and write in
transactions.

## Add the package

```swift
dependencies: [
    .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "1.8.0"),
],
targets: [
    .target(name: "MyStore", dependencies: [
        .product(name: "SQLiteSwift", package: "Swift-SQLite"),
    ]),
    .testTarget(name: "MyStoreTests", dependencies: [
        "MyStore",
        .product(name: "SQLiteSwiftTesting", package: "Swift-SQLite"),
    ]),
]
```

## Define migrations

Migrations are numbered `1, 2, 3, …` without gaps. Each one runs once, in its own
transaction, which also sets `PRAGMA user_version`.

```swift
import SQLiteSwift

let migrations = [
    SQLiteMigration(version: 1, name: "tasks", sql: """
        CREATE TABLE tasks (
            id TEXT PRIMARY KEY,
            version INTEGER NOT NULL DEFAULT 1,
            state TEXT NOT NULL,
            payload BLOB NOT NULL,
            expires_at INTEGER
        );
        """),
    SQLiteMigration(version: 2, name: "expiry index") { tx throws(SQLiteError) in
        try tx.execute("CREATE INDEX tasks_by_expiry ON tasks(expires_at)")
    },
]
```

Never edit or remove a migration after it shipped; add a new one. To enforce that,
turn on ``SQLiteConfiguration/verifiesMigrationChecksums``: every applied migration's
checksum is recorded, and an edited one stops the next open with
``SQLiteError/Code/migrationModified`` before any new migration runs. A SQL
migration's checksum covers its SQL text; a closure migration's only its version and
name.

## Open the database

```swift
var configuration = SQLiteConfiguration(path: databasePath)
// Defaults: WAL, 1 writer + 4 readers, synchronous=FULL, 5 s busy timeout,
// 1 MiB result budget, 16 MiB hard cap, 10,000 rows per query.
let database = try await SQLiteDatabase.open(configuration, migrations: migrations)
defer { Task { await database.close() } }
```

If the file was written by newer code (its `user_version` is higher than your
migration count), `open` throws ``SQLiteError/Code/schemaTooNew`` and writes
nothing.

To make sure you never open someone else's file, give it an identity. New files get
it before anything else is written; existing files must carry it, or `open` throws
``SQLiteError/Code/fileIdentityMismatch`` without touching them:

```swift
configuration.fileIdentity = SQLiteFileIdentity(applicationID: 0x4D43_5054)  // "MCPT"
```

## Write

`write` runs its closure in a `BEGIN IMMEDIATE` transaction on the writer
connection's thread and returns after `COMMIT`. If the closure throws, the
transaction rolls back.

```swift
try await database.write { tx throws(SQLiteError) in
    try tx.execute(
        "INSERT INTO tasks (id, state, payload, expires_at) VALUES (?, ?, ?, ?)",
        [.text(id), "working", .blob(canonicalJSONBytes), tx.deadline(after: .seconds(3600)).sqliteValue])
}
```

Values pass as ``SQLiteValue``. Store JSON as canonical bytes in a BLOB;
SQLiteSwift doesn't interpret them.

## Compare-and-set

Use a version column for optimistic concurrency. A conflict is a result value, so
your store decides what it means.

```swift
let result = try await database.write { tx throws(SQLiteError) in
    try tx.compareAndSet(
        table: "tasks", id: .text(id), expectedVersion: readVersion,
        assignments: [SQLiteAssignment("state", "completed")])
}
switch result {
case .updated(let newVersion): ...
case .conflict(let currentVersion): ...
case .notFound: ...
}
```

To discard other changes on a conflict, use ``SQLiteDatabase/writeOrRollback(limits:_:)``
and return `.rollback(value)`.

Add a typed guard to make the update conditional on more than the version, in the
same atomic statement. Values are bound, never pasted into SQL:

```swift
let result = try await database.write { tx throws(SQLiteError) in
    try tx.compareAndSet(
        table: "tasks", id: .text(id), expectedVersion: readVersion,
        assignments: [SQLiteAssignment("state", "cancelled")],
        alsoRequire: .notIn("state", ["completed", "failed", "cancelled"]))
}
// .guardFailed(currentVersion:) means: right version, but already terminal.
```

## Read

`read` runs on a reader connection in a deferred transaction, so every statement in
the closure sees the same snapshot.

```swift
let rows = try await database.read { tx throws(SQLiteError) in
    try tx.query("SELECT id, state FROM tasks WHERE state = ?", ["working"],
                 limits: SQLiteQueryLimits(maxRows: 100))
}
```

Results are never silently truncated. Too many rows throw
``SQLiteError/Code/rowLimitExceeded``; too many bytes throw
``SQLiteError/Code/resultTooLarge``. For a single large value, use
``SQLiteTransaction/readBlob(table:column:keyColumn:key:maxBytes:)``. It checks
`length(column)` before loading anything. To read ranges of a value, or fill one in
parts after inserting `zeroblob(n)`, open it with
``SQLiteTransaction/withBlob(table:column:rowID:writable:_:)``. Values stay bounded by
``SQLiteLimits/hardMaxResultBytes``; store larger objects as chunk rows (see
Documentation/AssetIO.md in the repository).

`query` decodes TEXT into `String`, which repairs invalid UTF-8. When stored bytes
must come back exactly (canonical JSON, hashed content), use
``SQLiteTransaction/queryRaw(_:_:limits:)`` and
``SQLiteTransaction/executeRaw(_:_:)`` with ``SQLiteRawValue``.

## Store and query JSON

SQLite's JSON functions are available on every platform (Apple's system SQLite and
the engine compiled on Linux). Store documents as JSONB, filter by path, search in
arrays and index a path, with every value bound:

```swift
// Migration: a JSONB column that only accepts well-formed JSONB, and an index on a path.
SQLiteMigration(version: 1, name: "docs", sql: """
    CREATE TABLE docs (id INTEGER PRIMARY KEY, body BLOB NOT NULL CHECK (json_valid(body, 8)));
    CREATE INDEX docs_status ON docs (body ->> '$.status');
    """)

try await database.write { tx throws(SQLiteError) in
    try tx.execute("INSERT INTO docs (body) VALUES (jsonb(?))", [.text(jsonText)])
}
let open = try await database.read { tx throws(SQLiteError) in
    try tx.query("SELECT id, json(body) FROM docs WHERE body ->> '$.status' = ?", ["open"])
}
let tagged = try await database.read { tx throws(SQLiteError) in
    try tx.query("SELECT DISTINCT d.id FROM docs d, json_each(d.body, '$.tags') t WHERE t.value = ?", ["swift"])
}
```

Typed predicates build the same conditions without writing SQL, wherever a
``SQLitePredicate`` is accepted (keyset paging, guarded compare-and-set, the model
layer's `fetchAll(_:where:)` and live results):

```swift
let filter: SQLitePredicate = .and([
    .equals("body", path: "$.status", "open"),
    .contains("body", path: "$.tags", "swift"),     // the array holds the value
    .greaterThan("body", path: "$.n", 2),
])
```

A ``SQLiteJSONPath`` accepts `$`, `.name` and `[index]` steps only. It is checked and
written into the SQL as a literal, so an index on the same path is used; values are
bound.

The index is used when the query names the same path literally (`body ->> '$.status'`).
Integers above 2^53 stay exact. `jsonb_set` changes one field in place. When the
exact bytes of a canonical JSON encoding matter (hashes, signatures), store those
bytes as a BLOB and read them with ``SQLiteTransaction/queryRaw(_:_:limits:)``
instead.

## Page through rows

For bounded batch scans (recovery after a restart, expiry sweeps), use keyset
pagination over `NOT NULL` key columns that identify a row uniquely:

```swift
var cursor: SQLiteKeysetCursor?
repeat {
    let page = try await database.read { [cursor] tx throws(SQLiteError) in
        try tx.queryPage(
            table: "tasks", columns: ["id", "state"], keyColumns: ["created_at", "id"],
            after: cursor, filter: .notIn("state", ["completed", "failed", "cancelled"]),
            limit: 100)
    }
    // handle page.rows
    cursor = page.nextCursor
} while cursor != nil
```

## Expiry and time

Expiry helpers read time only from ``SQLiteConfiguration/clock``. Inject
`SQLiteManualClock` from SQLiteSwiftTesting in tests.

```swift
try await database.write { tx throws(SQLiteError) in
    try tx.deleteExpired(from: "tasks", expiresAtColumn: "expires_at", limit: 500)
}
```

## Bound time and work

Give an operation a deadline or an instruction budget, per call or for the whole
database (``SQLiteConfiguration/operationLimits``). The deadline also covers the wait
for a connection and for locks. A stopped operation is rolled back and throws
``SQLiteError/Code/deadlineExceeded`` or ``SQLiteError/Code/instructionLimitExceeded``:

```swift
let rows = try await database.read(limits: SQLiteOperationLimits(timeout: .seconds(2))) { tx throws(SQLiteError) in
    try tx.query("SELECT id FROM tasks WHERE state = ?", ["working"])
}
```

## Commit outcomes

`write` returns after `COMMIT` succeeded. When it throws, the transaction was not
committed, with one exception: ``SQLiteError/Code/commitOutcomeUnknown`` means
`COMMIT` was issued, failed, and the transaction is no longer open, so the write may
or may not be durable. Generate keys before the write, and on this error resolve with
``SQLiteDatabase/resolveCommit(limits:_:)`` before replying to anyone. It reads the
key on a fresh connection:

```swift
do {
    try await database.write { tx throws(SQLiteError) in
        try tx.execute("INSERT INTO tasks (id, state, payload) VALUES (?, ?, ?)",
                       [.text(id), "working", .blob(bytes)])
    }
} catch where error.code == .commitOutcomeUnknown {
    let exists = try await database.resolveCommit { tx throws(SQLiteError) in
        try tx.queryOne("SELECT 1 FROM tasks WHERE id = ?", [.text(id)]) != nil
    }
    // reply only if `exists`
}
```

`write` throws only `SQLiteError`, so the `catch where` clause reads `error.code`
directly. Prefer it to the shorter `catch SQLiteError.Code.commitOutcomeUnknown`
when the `catch` body awaits: Swift 6.2.x debug builds can crash the compiler on
that pattern combined with `try await` in the handler. Swift 6.4 is not affected.

![A write either rolls back before COMMIT, commits, fails at COMMIT while the transaction is still open and rolls back with a typed error, or fails at COMMIT after the transaction ended, which leaves the outcome unknown until resolveCommit decides it with a fresh read.](commit-outcomes)

``SQLiteDatabase/writeReportingOutcome(limits:_:)`` returns the same three outcomes
as a ``SQLiteCommitOutcome`` value instead of throwing.

## Back up, check and maintain

Backups run from one read snapshot, so writes continue meanwhile and the copy shows
exactly the state at its start. The destination must not exist; a stopped or failed
backup leaves no file behind.

```swift
try await database.backup(to: backupPath, limits: SQLiteOperationLimits(timeout: .seconds(60))) { step in
    print("\(step.copiedPages) / \(step.totalPages) pages")
}
try await database.vacuum(into: compactCopyPath)  // a compacted snapshot without free pages

let report = try await database.quickCheck()      // or integrityCheck() for the full check
if !report.isIntact { alert(report.problems) }
```

Nothing runs in the background. Call maintenance when your service decides:
``SQLiteDatabase/checkpoint(_:)``, ``SQLiteDatabase/optimize(limits:)`` (refreshes
query-planner statistics; cheap) and, for files created with
``SQLiteAutoVacuum/incremental``, ``SQLiteDatabase/incrementalVacuum(pages:limits:)``.

## Observe operations

Give the configuration an ``SQLiteObserver`` to feed metrics, traces or logs. It sees
every operation (reads, writes, commit resolution, backups and maintenance) with
its kind, the wait for a connection, the duration and the outcome. Both callbacks
run on the calling task, so task-local context such as a tracing context is
available:

```swift
struct SlowOperations: SQLiteObserver {
    func operationDidFinish(_ report: SQLiteOperationReport, context: Void) {
        if report.duration > .milliseconds(100) {
            print("slow \(report.operation.kind): \(report.duration), waited \(report.connectionWait)")
        }
    }
}
configuration.observer = SlowOperations()
```

## Cancellation, busy and errors

Every error is a ``SQLiteError``. Match on its ``SQLiteError/code``, with a `default`
branch, because new codes can arrive in minor releases:

```swift
do throws(SQLiteError) {
    try await database.write { tx throws(SQLiteError) in ... }
} catch {
    switch error.code {
    case .busy: scheduleRetry()
    case .constraint: reportConflict(error.details)
    default: throw error
    }
}
```

- Cancelling the calling task interrupts the running statement, rolls back and
  throws ``SQLiteError/Code/interrupted``.
- If another process holds the write lock longer than
  ``SQLiteConfiguration/busyTimeout``, the call throws ``SQLiteError/Code/busy``.
- A full disk (or `max_page_count`) throws ``SQLiteError/Code/full``; the
  transaction is rolled back and the database stays usable.
- A database file that isn't writable fails at open with ``SQLiteError/Code/readOnly``;
  a missing or inaccessible directory with ``SQLiteError/Code/cantOpen``. I/O errors
  arrive as ``SQLiteError/Code/ioError`` with SQLite's extended code in
  ``SQLiteError/details``.
- On Apple platforms, writes are synced with `F_FULLFSYNC` by default
  (``SQLiteConfiguration/appleFullFSync``). ``SQLiteDatabase/effectiveSettings()``
  reports the settings in force.

## Test failure handling

`SQLiteSwiftTesting` can make a real failure happen, so your store's handling of it
is tested, not assumed:

```swift
try await database.injectFault(.commitOutcomeUnknown)
// The next committing write throws commitOutcomeUnknown; resolveCommit finds nothing.
```

## Test your store with the conformance kit

```swift
import SQLiteSwiftTesting
import Testing

@Test(arguments: SQLiteConformanceKit.Check.allCases)
func conformance(check: SQLiteConformanceKit.Check) async {
    let kit = SQLiteConformanceKit(migrations: migrations)
    let result = await kit.run(check)
    #expect(result.outcome == .passed, "\(result.notes)")
}
```

The kit checks migrations, refusal of newer schemas, compare-and-set conflicts,
commit failures and outcomes, busy contention, cancellation, deadlines and
instruction budgets, WAL checkpoints, recovery from a crash image taken in the middle
of a write, `SQLITE_FULL`, the settings in force and the file identity, all with
your migrations and configuration.
