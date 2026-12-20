# SQL projections experiment (Q1, #67)

Not part of the library. This package runs read-only queries emitted by
[Swift-SQL](https://github.com/ThorFuchs/Swift-SQL) at the reviewed revision
`25233f0b7a1cafcd603e906b2835447f00d25608` through SQLiteSwift's
`SQLiteTransaction.queryRaw`. It compares every raw value with the same query
written by hand, on the same data and in the same read. The root package gains no
dependency.

```text
cd Experiments/SQLProjections && swift test
```

## Results (Linux x86_64, Swift 6.4.2, SQLite 3.54.1)

These fixtures give identical rows, including exact TEXT bytes:

| Fixture | Emitter profile | Emitted SQL (abridged) |
| --- | --- | --- |
| Aliased join, bound filter, total order | baseline | `… FROM "notes" AS "n" INNER JOIN "authors" AS "a" ON (…) WHERE ("n"."created_on" >= ?1) ORDER BY …` |
| Grouped aggregate over LEFT JOIN | baseline | `SELECT "a"."name", count("n"."id"), total(…), avg(…) … GROUP BY "a"."id" ORDER BY count("n"."id") DESC, "a"."name"` |
| Window over dates, tie by id | `.f2c` | `row_number() OVER (PARTITION BY strftime(?2, …) ORDER BY "n"."created_on", "n"."id")` |
| JSON projection | `.f2d` | `("n"."meta" ->> ?1), json_type("n"."meta", ?2)` |
| FTS5 rank | `.f2d` | `bm25("notes_fts") … WHERE ("notes_fts" MATCH ?1) ORDER BY bm25("notes_fts"), "n"."id"` |

The upstream adapter's own tests (16) also pass unchanged. They were run
against its pinned SQLiteSwift `57e5063`, and against `main` at `e30f56e` in a
throwaway consumer whose dependency pointed only at that checkout.

## Findings

- **The adapter cannot be consumed remotely.** `Adapters/SQLite` is a separate
  package inside the Swift-SQL repository with a path dependency on its root.
  SwiftPM cannot depend on it by URL. This experiment therefore repeats its value
  transport, about ten lines: SQL as emitted, and each binding converted without
  coercion. Whether to publish the adapter is Swift-SQL's decision.
- **Result names differ.** An unaliased column is named after its expression text,
  for example `count("n"."id")` when emitted and `count(n.id)` when written by
  hand. Map by position, or alias every column that is looked up by name.
- **Explicit SQL is still needed for vector search.** The emitter has no form for
  SQLite-Vector's table-valued `vector_full_scan(...)`, so vector ranks stay
  hand-written SQL. Swift-SQL's README lists only the F1 surface; the
  pinned revision already admits windows (F2C), JSON (F2D) and FTS5 auxiliary
  functions.
