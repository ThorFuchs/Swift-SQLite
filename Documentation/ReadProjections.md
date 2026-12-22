# Read-only projections

A read-only projection is the result of a query of any shape: a join, an
aggregate, a window, a computed value, JSON, or a search rank. It is not a
record. It has no persistent identity, edit version or association, and
SQLiteSwift needs no new API to map it. This page records what was qualified for
#67 and how to map such results with the existing API.

## Mapping with the existing API

Map each row by position into a plain value, inside the caller's transaction:

```swift
struct NoteByAuthor {
    var noteID: Int64, title: String, author: String
    init(_ row: SQLiteRow) throws(SQLiteError) {
        noteID = try row.integer(0); title = try row.text(1); author = try row.text(2)
    }
}

let rows = try await database.read { tx throws(SQLiteError) in
    try tx.query("""
        SELECT n.id, n.title, a.name FROM notes AS n JOIN authors AS a ON a.id = n.author_id
        WHERE n.created_on >= ? ORDER BY a.name, n.created_on, n.id
        """, ["2026-03-10"], limits: SQLiteQueryLimits(maxRows: 500))
      .map { row throws(SQLiteError) in try NoteByAuthor(row) }
}
```

- **Positions are the contract.** `row["name"]` returns the first column with that
  name, or `nil`. Duplicate aliases are allowed, and an unaliased column is named
  after its expression text, which differs between generated and hand-written SQL.
- **Typed accessors refuse other storage classes** with `typeMismatch`. The
  exception is `real(_:)`, which converts an integer and can lose precision above
  2^53. Read exact integers with `integer(_:)`.
- **Limits apply to the whole result.** `rowLimitExceeded` and `resultTooLarge`
  fail the read before any row is mapped.
- **One read is one snapshot.** Several projections in one `read` see the same
  data even while another task commits. Cancelling the task makes the next
  statement fail with `interrupted`.
- **Exact bytes.** Use `queryRaw` with `SQLiteRawValue` bindings when TEXT must stay
  byte-exact, for example with embedded NUL or with NFC and NFD kept apart.
  SQL NULL, empty text and an empty BLOB stay distinct.
- **JSON.** A missing member and SQL NULL both read as `.null`. JSON `null` reads as
  the text `null` (`->`) or as the type name `null` (`json_type`). Use `json_type`
  when the difference matters.

`Tests/SQLiteSwiftTests/ReadProjectionTests.swift` covers each point above against
the vendored engine: an aliased join, a grouped aggregate, a window over dates,
computed scalars, JSON, an FTS5 rank, zero rows, ties, aliases, exact values,
precision, limits, cancellation, snapshots and the read-only reader.

## Generated SQL

[Swift-SQL](https://github.com/ThorFuchs/Swift-SQL) emits SQL text with ordered
bindings. Its output runs unchanged through `queryRaw`, and gives the same rows as
the hand-written SQL, for every fixture in
`Experiments/SQLProjections` (join, aggregate, window, JSON, FTS5 rank). Vector
search (`vector_full_scan`) still needs explicit SQL; `Tests/SQLiteSwiftVectorTests/VectorProjectionTests.swift` maps a vector rank and a hybrid FTS5 plus vector ranking that way. SQL text and bindings remain
authoritative either way. SQLiteSwift doesn't depend on Swift-SQL.

## Recommendation

No API addition. The existing typed accessors, `query` and `queryRaw` with their
limits, and the caller's `read` cover arbitrary projections. A shared
`init(row:)` protocol is a one-line convention in the consumer and doesn't need
to be part of the library. `SQLiteRecord` remains reserved for managed records
with an identity.
