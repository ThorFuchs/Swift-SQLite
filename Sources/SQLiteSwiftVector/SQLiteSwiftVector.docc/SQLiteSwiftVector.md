# ``SQLiteSwiftVector``

Exact vector search with SQLite-Vector, compiled into SQLiteSwift's own engine.

## Overview

Enable the `SQLiteVector` trait to compile SQLite-Vector in. The trait adds no
package dependency and enables `IsolatedEngine`, so Apple platforms link the
vendored SQLite instead of the system library:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "1.8.0", traits: ["SQLiteVector"]),
// target: .product(name: "SQLiteSwiftVector", package: "Swift-SQLite")
```

Declare the vector columns in the configuration. Migrations create the tables; at
open the writer and every reader are prepared to search them:

```swift
let docs = SQLiteVectorColumn(table: "docs", column: "emb", dimension: 384)
var configuration = SQLiteConfiguration(path: path)
configuration.vectorColumns = [docs]
let database = try await SQLiteDatabase.open(configuration, migrations: migrations)
```

Bind embeddings as ``SQLiteEmbedding``, which checks the dimension, finite
elements and, for cosine columns, a non-zero norm. Queries stay SQL:

```swift
try await database.write { tx throws(SQLiteError) in
    try tx.execute("INSERT INTO docs (body, emb) VALUES (?, ?)",
                   [.text(body), try SQLiteEmbedding(values, for: docs).sqliteValue])
}
let ids = try await database.read { tx throws(SQLiteError) in
    try tx.query("""
        SELECT d.id FROM vector_full_scan('docs', 'emb', ?) AS v CROSS JOIN docs AS d ON d.id = v.rowid
        WHERE d.tier = 'gold' ORDER BY v.distance, d.id LIMIT 10
        """, [query.sqliteValue])
}
```

Filter in the streaming form shown above. Filtering the result of a global top-k
returns too few rows when the filter is selective.

## Topics

### Columns and values

- ``SQLiteVectorColumn``
- ``SQLiteEmbedding``

### Build information

- ``SQLiteVectorSearch``
