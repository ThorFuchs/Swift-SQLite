# Vector search (`SQLiteSwiftVector`, `SQLiteVector` trait)

`SQLiteSwiftVector` adds exact vector search to SQLiteSwift with
[SQLite-Vector](https://github.com/sqliteai/sqlite-vector) 1.2.0, compiled from
vendored source into the package's own engine. Queries stay SQL that the caller
writes; the product declares vector columns, prepares every connection to search
them, and validates embeddings before they reach SQL.

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "1.8.0", traits: ["SQLiteVector"])
// target dependency:
.product(name: "SQLiteSwiftVector", package: "Swift-SQLite")
```

```text
swift test --traits SQLiteVector --scratch-path .build/vector
```

The trait is off by default and adds no package dependency. It enables
`IsolatedEngine` (see [IsolatedEngine.md](IsolatedEngine.md)): the extension can be
compiled only into the vendored engine, so Apple apps link it instead of the system
SQLite, about 1 MB more code. `SQLiteEmbedding` and `SQLiteVectorColumn` build
without the trait; declaring vector columns without it fails the open with
`invalidConfiguration`.

## Declaring columns

```swift
import SQLiteSwift
import SQLiteSwiftVector

let docs = SQLiteVectorColumn(table: "docs", column: "emb", dimension: 384, metric: .cosine)
var configuration = SQLiteConfiguration(path: path)
configuration.vectorColumns = [docs]

let migrations = [
    SQLiteMigration(version: 1, name: "docs", sql: """
        CREATE TABLE docs (
            id INTEGER PRIMARY KEY,
            body TEXT NOT NULL,
            emb BLOB NOT NULL CHECK (typeof(emb) = 'blob' AND length(emb) = 1536)
        );
        """)
]
let database = try await SQLiteDatabase.open(configuration, migrations: migrations)
```

At open, with a non-empty list:

1. The writer registers SQLite-Vector right after it is configured, as SQLiteSwift's
   own work. Registration creates the metadata table `_sqliteai_vector` if the file
   has none.
2. Migrations run, so vector tables are created by ordinary migrations.
3. The writer prepares each declared column with `vector_init`. A column that does
   not exist fails the open.
4. Each reader registers and prepares the same columns. Readers stay `query_only`:
   neither step writes.

Registration is per connection. Nothing uses `sqlite3_auto_extension`, extension
loading stays compiled out, and no `sqlite3*` handle is public.

## Read-only sources

`SQLiteSource` connections (files opened `.live` or `.immutable`, and images) never
register SQLite-Vector, even when the file already carries `_sqliteai_vector`.
Ordinary reads work. A vector function fails with `SQLiteError.Code.sqlite`
(`no such function`), and the source is not written. Nothing creates metadata,
opens the file for writing, or replaces the search silently.
`SQLiteVectorSearch.isAvailable` reports only what the build contains. Whether a
connection can search shows when it runs the query.

## Embeddings

SQL cannot check float bits, and SQLite-Vector validates only query vectors. Bind
`SQLiteEmbedding`, which checks the element count, that every element is finite,
and for cosine columns a non-zero norm:

```swift
let embedding = try SQLiteEmbedding(values, for: docs)   // throws invalidArgument
try await database.write { tx throws(SQLiteError) in
    try tx.execute("INSERT INTO docs (body, emb) VALUES (?, ?)", [.text(body), embedding.sqliteValue])
}
```

`sqliteValue` is a BLOB of little-endian FLOAT32 values.
`SQLiteEmbedding(value, dimension:)` reads one back and throws
`invalidStoredValue` for anything else. The `CHECK` above refuses NULL, text and
wrong lengths in SQL as well. Model, revision, normalization and dimension belong
to the schema, and vectors are compared only within one model identity.

Empty content can make an embedder return a zero vector. A cosine column refuses it.
Store no embedding for that row (or report it), rather than a placeholder vector.

## Queries

Results are exact: `vector_full_scan` compares the query with every row.

```sql
-- Exact top-k.
SELECT rowid, distance FROM vector_full_scan('docs', 'emb', ?, 10) ORDER BY distance, rowid;

-- Filtered top-k: stream every distance, filter, then limit.
SELECT d.id FROM vector_full_scan('docs', 'emb', ?) AS v CROSS JOIN docs AS d ON d.id = v.rowid
WHERE d.tier = 'gold' ORDER BY v.distance, d.id LIMIT 10;
```

Never filter the result of a global top-k: with a selective filter it returns few
or no rows. The streaming form costs about one full scan, 1.1× the global top-k in
the measurements below. A hybrid ranking fuses FTS5 `bm25` ranks and vector ranks
by reciprocal rank fusion in one statement; the scoped variant puts the filter into
both lists.

Put the scan first and join with `CROSS JOIN`, which fixes the order in SQLite.
SQLite-Vector tells the planner that a top-k scan costs almost nothing. With a plain
`JOIN` and an indexed filter the planner may repeat the scan for every matching row:
the same result took 0.6 s instead of 7 ms with 100 matching rows out of 10,000.

Searches read the rows themselves, so they follow every insert, update, delete,
rollback and reopen. A read keeps its snapshot while a write commits. A scan stops at
the operation's limits, such as `maxInstructions`.

## Quantized search

Use `vector_full_scan`. SQLite-Vector's quantized index (`vector_quantize`,
`vector_quantize_scan`) can return wrong results without an error, so this product
doesn't support it for answers that must be right:

- The index is a copy. Later inserts are missing and deleted rows still appear until
  the next `vector_quantize`.
- Each connection reads the index's scales only when it opens. Readers that are open
  while `vector_quantize` runs keep the old scales and return wrong distances until the
  database is closed and opened again.
- After a rollback of `vector_quantize`, the writer keeps the scales that were rolled back.

`vector_quantize` writes, so readers refuse it with `readOnly`. `VectorStateTests`
records each of these cases and will show when an update of SQLite-Vector changes one.

## Measurements

10,000 clustered vectors, cosine distance, k = 10, 100 queries; the median of three
runs on Linux x86_64 (Intel Xeon 2.10 GHz, 4 cores, SQLite 3.55.0, SQLite-Vector 1.2.0,
release build). They are not Apple numbers.

| | 384 dimensions | 768 dimensions |
| --- | --- | --- |
| Exact top-k, p50 / p95 | 7.1 / 9.4 ms | 13.3 / 15.8 ms |
| Exact top-k, recall | 1.00 | 1.00 |
| Filtered (1 % of rows), p50 / p95 | 7.8 / 9.1 ms | 13.8 / 17.4 ms |
| Filtered, recall | 1.00 | 1.00 |
| Filter after a global top-k, recall | 0.01 | 0.01 |
| Insert 10,000 rows in one transaction | 81 ms | 143 ms |
| Update one row, one transaction, p50 | 0.09 ms | 0.09 ms |
| Open an existing database | 3.0 ms | 2.9 ms |
| Peak memory added by insert and search | 6 MiB | 6 MiB |
| File size (vectors alone) | 19.7 MiB (14.6) | 39.3 MiB (29.3) |
| Quantized top-k, p50, for comparison | 3.4 ms | 7.5 ms |
| Quantized top-k, recall | 0.98 | 0.99 |

A scan reads every row, so its time grows with the number of rows and dimensions.
Repeat the measurements with [Experiments/VectorBenchmark](../Experiments/VectorBenchmark).

## Limits

- Elements are FLOAT32 only, with cosine, L2 and dot-product distances.
- No `unsafeFlags`: AVX2 and AVX-512 kernels compile empty, so distances use SSE2 on
  x86_64 and NEON on arm64.
- `SQLiteVectorSearch.extensionVersion` reports the compiled-in version, or `nil`
  without the trait.

## Build checks

- `Scripts/verify-vector-vendor.sh`: the vendored files match
  `Sources/CSQLiteSwiftVector/PROVENANCE.md`.
- `Scripts/generate-vector-prefix.sh --check`: `vector_symbols.h` renames every
  external symbol SQLite-Vector defines on this architecture. Without `--check` it
  updates the header; run it on x86_64 and arm64 after an update.
- `Scripts/check-vector-engine.sh`: both of the above, then a build with the trait
  and an `nm` inventory. `CSQLiteSwiftVector` may define only `sqliteswift_*`
  symbols and its three `csqliteswift_vector_*` entry points, and may reference no
  unprefixed `sqlite3_*` symbol.

Licenses: SQLite-Vector is Apache-2.0, and its FP16 headers are MIT. Both are listed
in THIRD_PARTY_NOTICES.md.
