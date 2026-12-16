# SQL syntax specimens (design, not compiled)

Each pair deliberately uses only explicit SQL semantics. Names are proposal
illustrations; emitted examples are canonical candidate text (renderer might
add harmless parentheses/identifier quoting). Binding vectors are ordered
separately. No runtime execution implied.

## S01 — relational selection and aggregation (F1)

```swift
let d = SQL.Table("documents").as("d")
let q = SQL.Select {
    d.column("category")
    SQL.CountAll().as("document_count")
    SQL.Sum(d.column("size_bytes")).as("total_bytes")
}
.from(d)
.where { SQL.Equal(d.column("status"), SQL.Bind("active")) }
.groupBy { d.column("category") }
.having { SQL.GreaterThan(SQL.CountAll(), SQL.Bind(1)) }
.orderBy { SQL.CountAll().desc() }
```

```sql
SELECT "d"."category", COUNT(*) AS "document_count",
       SUM("d"."size_bytes") AS "total_bytes"
FROM "documents" AS "d"
WHERE "d"."status" = ?
GROUP BY "d"."category"
HAVING COUNT(*) > ?
ORDER BY COUNT(*) DESC
```
Bindings: text active, integer 1 (in that order).

## S02 — join constraints versus row filters (F1)

```swift
let d = SQL.Table("documents").as("d")
let n = SQL.Table("notes").as("n")
let q = SQL.Select { d.column("id"); n.column("body") }
    .from(d)
    .join(n, kind: .left).on {
        SQL.And {
            SQL.Equal(d.column("id"), n.column("doc_id"))
            SQL.Equal(n.column("body"), SQL.Bind("keep"))
        }
    }
    .orderBy { d.column("id").asc() }
```
```sql
SELECT "d"."id", "n"."body"
FROM "documents" AS "d"
LEFT JOIN "notes" AS "n"
    ON ("d"."id" = "n"."doc_id" AND "n"."body" = ?)
ORDER BY "d"."id" ASC
```
Bindings: text keep. Putting the second predicate in .where is a different
query and must emit differently.

## S03 — JSON typed expressions and JSON table walker (F2)

```swift
let d = SQL.Table("documents").as("d")
let j = SQL.JSON.each(
    d.column("metadata"), path: .bound("$.tags")
).as("j")
let q = SQL.Select { d.column("id"); j.column("value") }
    .from { d; j }
    .where { SQL.Equal(j.column("value"), SQL.Bind("travel")) }
    .orderBy { d.column("id").asc(); j.column("key").asc() }
```

```sql
SELECT "d"."id", "j"."value"
FROM "documents" AS "d", json_each("d"."metadata", ?) AS "j"
WHERE "j"."value" = ?
ORDER BY "d"."id" ASC, "j"."key" ASC
```
Bindings: text $.tags, text travel. The JSON namespace can also offer explicit
binary variants (jsonb_each), not an implicit conversion or fallback.
For indexed JSON predicates, use a checked literal-path node, so index and query
share precisely the same expression shape.

## S04 — FTS5 (G)

```swift
let f = SQL.FTS5.Table("documents_fts")
let score = SQL.FTS5.bm25(f)
let q = SQL.Select { f.column("rowid"); score.as("score") }
    .from(f)
    .where { SQL.FTS5.match(table: f, query: SQL.Bind(searchText)) }
    .orderBy { score.asc(); f.column("rowid").asc() }
    .limit(SQL.Bind(20))
```

```sql
SELECT "documents_fts"."rowid", bm25("documents_fts") AS "score"
FROM "documents_fts"
WHERE "documents_fts" MATCH ?
ORDER BY bm25("documents_fts") ASC, "documents_fts"."rowid" ASC
LIMIT ?
```
Bindings: text searchText, integer 20. Quoting the FTS table argument
and native FTS query syntax must be tested with the pinned engine.

## S05 — vector provider as table-valued SQL function (G)

```swift
let v = SQL.Vector.fullScan(
    table: SQL.Bind("documents"),
    column: SQL.Bind("embedding"),
    query: SQL.Bind(embeddingBytes),
    k: SQL.Bind(20)
).as("v")
let q = SQL.Select { v.column("rowid"); v.column("distance") }
    .from(v)
```

```sql
SELECT "v"."rowid", "v"."distance"
FROM vector_full_scan(?, ?, ?, ?) AS "v"
```

Bindings: text documents, text embedding, BLOB embedding bytes, integer 20.
This is candidate syntax awaiting provider-bound parameter/column shape checks
against the pinned experiment; the existing vector fixture uses literal
table/column names and k. No runtime guarantee yet. If particular provider
arguments require literal-only syntax, the capability validator must diagnose
and use explicitly admitted literals, not interpolate or silently rewrite.
sqlite-vec's vec0 uses virtual-table MATCH/k syntax instead. No common KNN
semantic façade is asserted.

## S06 — UPSERT and RETURNING (F3)

```swift
let d = SQL.Table("documents")
let statement = SQL.Insert(into: d)
    .columns { SQL.ColumnName("id"); SQL.ColumnName("title") }
    .values { SQL.Row { SQL.Bind(42); SQL.Bind("Draft") } }
    .onConflict { SQL.IndexedColumn(SQL.ColumnName("id")) }
    .doUpdate {
        SQL.Assign(SQL.ColumnName("title"), SQL.Excluded.column("title"))
    }
    .returning { SQL.ColumnName("id"); SQL.ColumnName("title") }
```

```sql
INSERT INTO "documents" ("id", "title") VALUES (?, ?)
ON CONFLICT ("id") DO UPDATE SET "title" = "excluded"."title"
RETURNING "id", "title"
```
Bindings: integer 42, text Draft. Column-definition/assignment roles use
unqualified names in these SQLite positions; a ColumnRef does not imply
qualification everywhere. The renderer must enforce that role or require a
separate ColumnName node. Execute as a row-returning write in existing
transaction, with truthful result/commit separation.

## S07 — schema constraints and expression index (F3)

```swift
let d = SQL.Table("documents")
let create = SQL.CreateTable(d) {
    SQL.ColumnDef("id", type: .integer).primaryKey()
    SQL.ColumnDef("title", type: .text).notNull()
    SQL.ColumnDef("metadata", type: .text)
        .default(SQL.Literal.text("{}"))
    SQL.Check(SQL.JSON.valid(SQL.ColumnName("metadata")))
}.strict()

let index = SQL.CreateIndex("docs_kind", on: d) {
    SQL.JSON.extract(
        SQL.ColumnName("metadata"),
        paths: [.literal("$.kind")]
    )
}
```

```sql
CREATE TABLE "documents" (
  "id" INTEGER PRIMARY KEY,
  "title" TEXT NOT NULL,
  "metadata" TEXT DEFAULT '{}',
  CHECK (json_valid("metadata"))
) STRICT
```
```sql
CREATE INDEX "docs_kind" ON "documents" (json_extract("metadata", '$.kind'))
```

No bindings permitted in stored schema expressions; use checked literal nodes.
Both are separate SQL statements and migration admission remains separate.

## Renderer contract

`emit(profile:)` returns one value object with text and ordered binds; it
does not run, interpolate, execute, mutate or select an engine. Do not use
`String(describing: value)` as SQL syntax. Explicit raw statement execution
on the existing transaction remains available for unrepresented syntax. No
catch-all raw child can count toward DSL grammar coverage. Compile native
specimens as tests before treating any candidate name or shape as an API.
