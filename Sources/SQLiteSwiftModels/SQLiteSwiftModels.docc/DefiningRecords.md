# Defining, reading and writing records

Describe a record, create its table, and read and write it with explicit
expectations.

## Describe the record

A record is a `Sendable`, `Equatable` struct with an `id`. Its descriptor names the
table, the key column and one typed column per stored field:

```swift
import SQLiteSwift
import SQLiteSwiftModels

struct Article: SQLiteRecord {
    var id: String
    var title: String
    var publishedAt: Date?

    static let idColumn = SQLiteColumn("id", \Article.id, .text)
    static let titleColumn = SQLiteColumn("title", \Article.title, .text)
    static let publishedColumn = SQLiteColumn("published_at", \Article.publishedAt, .optional(.unixMilliseconds))

    static let descriptor = SQLiteRecordDescriptor(
        table: "articles", key: idColumn, columns: titleColumn, publishedColumn
    ) { row throws(SQLiteError) in
        Article(id: try row.value(idColumn), title: try row.value(titleColumn),
                publishedAt: try row.value(publishedColumn))
    }
}
```

Codecs convert exactly or refuse: text must be valid UTF-8, integers must fit,
dates must be whole milliseconds, a `Bool` is 0 or 1. A stored value a codec can't
read throws `SQLiteError.Code.invalidStoredValue` with the column's name.

## Create the tables

Each managed table has two more columns the model layer owns, `revision` and
`incarnation`. Add the store's own tables with
``SQLiteModelSchema/migration(version:name:)`` to your migration list:

```swift
let migrations = [
    SQLiteMigration(version: 1, name: "articles", sql: """
        CREATE TABLE articles (
            id TEXT PRIMARY KEY, title TEXT NOT NULL, published_at INTEGER,
            revision INTEGER NOT NULL CHECK (revision >= 1),
            incarnation BLOB NOT NULL);
        """),
    SQLiteModelSchema.migration(version: 2),
]
let database = try await SQLiteDatabase.open(configuration, migrations: migrations)
```

`verifySchema(for:)` on a transaction checks that the table has every mapped
column.

## Read

```swift
let snapshot = try await database.read { tx throws(SQLiteError) in
    try tx.fetch(Article.self, id: "intro")
}
```

`fetchAll(_:where:limits:)` returns the matching records in key order and never
truncates: more rows than the limit throw.

### Your own SQL

For joins, projections or an ordering of your own, write the SQL and let the
columns map to the record **by name**:

```swift
let tagged = try await database.read { tx throws(SQLiteError) in
    try tx.fetchAll(Article.self, sql: """
        SELECT a.* FROM articles a JOIN tags t ON t.article_id = a.id
        WHERE t.tag = ? ORDER BY a.title
        """, ["swift"])
}
```

The query returns every descriptor column plus `revision` and `incarnation` (alias
them with `AS` if a join renames or duplicates them); other columns are ignored. A
missing or ambiguous column is an error that names it.

## Write with an expectation

Every write says what it expects: ``SQLiteWriteExpectation/absent`` to insert, or
the ``SQLiteRecordVersion`` it read to update or delete. The outcome is a value:

- ``SQLiteRecordWriteOutcome/inserted(_:)`` and ``SQLiteRecordWriteOutcome/updated(_:)``
  carry the row as stored;
- ``SQLiteRecordWriteOutcome/conflict(current:)`` carries the row that is there
  instead;
- ``SQLiteRecordWriteOutcome/missing`` means the row is gone.

Busy databases, deadlines, cancellation and constraint violations stay errors.

## Batches and the change stream

Create one ``SQLiteModelStore`` per database. Its
``SQLiteModelStore/writeRecords(_:origin:limits:)`` runs a list of writes in one
transaction; the first conflict rolls them all back and is reported:

```swift
let store = SQLiteModelStore(database: database)
switch try await store.writeRecords([.insert(draft), .update(edited, expecting: version)]) {
case .committed(let reports): print(reports.map(\.summary))
case .rolledBack(let failure): print("write \(failure.index) found \(failure.summary)")
}
```

Subscribers get a snapshot and every batch committed after it:

```swift
let (articles, changes) = try await store.subscribe { tx throws(SQLiteError) in
    try tx.fetchAll(Article.self)
}
for await event in changes {
    switch event {
    case .committed(let batch): apply(batch.changes)
    case .resyncRequired: break  // subscribe again for a fresh snapshot
    }
}
```

Only writes made through the store in this process are published. Raw SQL, other
processes and other `SQLiteDatabase` instances are not seen.

## Live results on a server

``SQLiteModelStore/records(_:where:limits:bufferSize:)`` follows a filtered result
without the main actor, for example to push it over server-sent events:

```swift
for try await drafts in store.records(Article.self, where: .equals("status", "draft")) {
    try await send(drafts.map(\.value))
}
```

The first element is the current result; then a new one follows each batch that
changes it. Bursts are coalesced into one read, unchanged results are skipped, and
a full buffer leads to a fresh read instead of a gap. The sequence ends when its
task is cancelled or the store closes.

## Live projections: joins, aggregates and ranks

``SQLiteModelStore/projection(reading:limits:bufferSize:_:)`` follows any read-only
query the same way. You write the SQL, map the rows to an `Equatable` value and name
the tables the query reads; nothing is inferred from the SQL:

```swift
let tallies = store.projection(reading: ["articles", "readings"]) { tx throws(SQLiteError) in
    try tx.query("""
        SELECT a.title, count(r.id) FROM articles AS a
        LEFT JOIN readings AS r ON r.note = a.id GROUP BY a.id ORDER BY a.title
        """, limits: SQLiteQueryLimits(maxRows: 500))
      .map { row throws(SQLiteError) in Tally(title: try row.text(0), readings: try row.integer(1)) }
}
for try await snapshot in tallies { try await send(snapshot.value) }
```

Each element carries the store sequence it was read at, which never goes back. A
committed batch that touches a declared table leads to at most one new read, a
burst to one read, and a batch for any other table to none. Equal results are not
emitted, a rolled-back batch publishes nothing, and a full buffer or an unknown
commit outcome leads to a fresh read. Row and byte limits belong to the queries in
the closure; `limits` bounds each read's time and instructions.

The store sees only batches written through it. After raw SQL through the database,
a write by another store or `SQLiteDatabase` instance on the same file, another
process, or applying a sync or a restore, call ``SQLiteModelStore/requestResync()``:
every live result and subscription then reads a fresh snapshot. The projection
doesn't parse SQL, so a table missing from `reading` is a stale result, not an error.

## Resume after a restart

Give the store a ``SQLiteModelStore/ChangeLog`` (and add
``SQLiteModelSchema/changeLogMigration(version:name:)`` to the migrations). Every
committed batch is then also written to a bounded log in its own transaction, and a
consumer that remembers the last sequence it processed continues exactly there:

```swift
let store = SQLiteModelStore(database: database, changeLog: .retain(batches: 10_000))
for await event in try await store.subscribe(after: lastProcessedSequence) {
    switch event {
    case .committed(let batch):
        try await forward(batch)               // for example to a queue or a webhook
        lastProcessedSequence = batch.sequence // store it with your own progress
    case .resyncRequired:
        break  // the log no longer reaches back far enough: take a new snapshot
    }
}
```

The missed batches come first, then the live ones, with nothing lost or repeated
between them. When that can't be guaranteed (the log was pruned past the point,
the store is behind the consumer, or the missed batches don't fit the buffer) the
subscription delivers only `resyncRequired`.
