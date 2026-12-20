# Vector search (`SQLiteSwiftVector`, `SQLiteVector` trait)

`SQLiteSwiftVector` adds exact vector search to SQLiteSwift with
[SQLite-Vector](https://github.com/sqliteai/sqlite-vector) 1.2.0, compiled from
vendored source into the package's own engine. Queries stay SQL that the caller
writes; the product declares vector columns, prepares every connection to search
them, and validates embeddings before they reach SQL.

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "1.7.0", traits: ["SQLiteVector"])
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
SELECT d.id FROM vector_full_scan('docs', 'emb', ?) AS v JOIN docs AS d ON d.id = v.rowid
WHERE d.tier = 'gold' ORDER BY v.distance, d.id LIMIT 10;
```

Never filter the result of a global top-k: with a selective filter it returns few
or no rows. The streaming form costs about one full scan, 1.2–1.4× the global top-k
in the V1 measurements. A hybrid ranking fuses FTS5 `bm25` ranks and vector ranks
by reciprocal rank fusion in one statement; the scoped variant puts the filter into
both lists.

`vector_quantize` writes metadata, so it runs only in a write. Readers refuse it
with `readOnly`.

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
