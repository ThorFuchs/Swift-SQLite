# The integrated SQLite profile in an outside consumer

Issue #72 asks whether the qualified capabilities work together through one managed
database in a package that consumes Swift-SQLite like anyone else would.
`Experiments/IntegratedConsumer` is that package. It depends on the public repository
at a fixed revision, owns its schema, fixtures and policies, and runs every scenario in
a fresh temporary directory. Nothing in it is part of the library.

```text
cd Experiments/IntegratedConsumer
./run.sh            # pinned revision: default, Vector and Changesets graphs, both adapter graphs
./run.sh --local    # the same against this checkout
```

## Capability matrix

Measured on Linux x86_64 with Swift 6.4.2, release builds, Swift-SQLite pinned at
`dc8c574` (main after #100), SQLite 3.55.0. The three graphs differ only in the feature
their trait adds; the `Changesets` graph is the default one plus logical changesets.
Times are single runs, some at the earlier pin `80110a7`,
and vary by more than a factor of two.

| Scenario | Issue | Default graph | `Vector` trait | What it proves |
| --- | --- | --- | --- | --- |
| Coherent revision | #65, #69 | pass (16 checks, 45 ms) | pass | Records, JSONB documents and a scoped exact-key mapping commit as one revision. A failing write rolls back every participating row, before and after close and reopen. |
| KVSQLite consumer | #69 | pass (9 checks), separate graph | – | `KVAdapterGraph` pins Swift-KV-SQLite at `707e7a7` and the same Swift-SQLite revision. Two maps, a document and the revision row commit as one transaction. A failing insert rolls all of them back, before and after reopen. Both spellings of `é`, a JSON null and exact numbers survive, and a `backup(to:)` copy holds the recovery point. The graph adds Swift-KV-SQLite, Swift-KV and Swift-JSON only. |
| Read queries | #67 | pass (6, 11 ms) | pass | Ordered join, rolling 7-day window and rank, and an indexed JSONB filter, each equal to a Swift computation. The plan uses the generated-column index. |
| Typed projections | #67 | pass (3, 13 ms) | pass | Grouped rows map to Swift values exactly. Absent member, JSON null and SQL NULL stay distinct. Integers above 2^53 stay exact. A duplicate label is visible. |
| Swift-SQL adapter | #67 | pass, separate graph | – | `SQLAdapterGraph` pins Swift-SQL main at `d09b2e0`, where the adapter became a trait product (trait `SQLiteAdapter`) and the same Swift-SQLite revision. The builder's ordered join and time-series report, run through `SQLSQLiteAdapter` in a caller-owned read, return exactly the hand-written SQL's raw rows. The graph holds Swift-SQL and Swift-SQLite only. |
| Managed invalidation | #68 | pass (3, 7 ms) | pass | A live record query emits after writes it can see and stays quiet for others. |
| Observed projections | #68 | pass (6, 12 ms) | pass | An aggregate over `tasks` through `projection(reading:)`: the first element is the current result, a store batch on a declared table leads to a new read, a write to another table or one that leaves the result unchanged emits nothing, and `requestResync()` picks up a raw SQL write the store can't see. Snapshot sequences never decrease. |
| Lexical search | #66 | pass (4, 12 ms) | pass | FTS5 finds exactly the matching documents, ranks stably, follows edits, and passes `integrity-check`. |
| Vector and hybrid search | #66 | pass: fails explicitly (4, 5 ms) | pass (7, 17 ms) | With the trait: exact top-k equal to a Swift cosine reference, exact ties ordered by id, hybrid ranking equal to reciprocal rank fusion recomputed in Swift. Stale embeddings are counted and never ranked. Without it: `isAvailable` is false, declaring vector columns fails the open with `invalidConfiguration`, and a vector query is an error, never an empty result. |
| Payload ranges | #70 | pass (4, 31 ms) | pass | A 3 MiB asset filled and read in 64 KiB parts through `withBlob`. Ranges past the end are refused, a changed row expires the handle, and a whole-value select stays within the default budget. |
| Reconstruction | #71 | pass (5, 31 ms) | pass | After a deletion in the live store, the `backup(to:)` copy passes `integrity_check`, equals the recovery point row for row, and its rebuilt FTS5 index returns the same ranking. |
| Logical changesets | #71 | pass: fails explicitly (2, 9 ms) | same as default | With the `Changesets` trait (7 checks, 88 ms): one revision with inserts, updates and deletes across five tables travels as a 2.5 KiB encoded value to a second store. Every authoritative table then equals the source, and the replica's full-text index followed through its own triggers. Applying it twice is a `changesetConflict` and leaves nothing behind. Without the trait, capturing fails with `invalidConfiguration` and the write rolls back. See RecoveryAndChangesets.md. |
| Read-only sources | #72 | pass (22, 11 ms) | pass | An immutable sealed file, an in-memory image and a live source, all confined to declared tables. See below. |

Release builds took 29 to 34 s from a clean scratch directory; the executable, not
stripped, is 8.2 MiB in the default graph, 8.6 MiB with `Vector` and 8.7 MiB with
`Changesets`. `swift package show-dependencies` lists only Swift-SQLite, with no
transitive package, in all three graphs.

**macOS:** the "Apple runtime" workflow runs `run.sh` on macOS arm64 (Xcode 27.2, Swift
6.4.2), where the default graph uses the system SQLite. Every scenario of the default,
`Vector` and adapter graphs passed there on 25 December 2026, at the earlier pin
`80110a7`. The workflow runs again whenever this package changes.

## Findings

- **Invalid JSONB is refused, but not as a constraint.** With a generated column
  that reads the body (`body ->> '$.status'`), SQLite evaluates it before the
  `CHECK (json_valid(body, 8))` and fails with "malformed JSON" (`SQLiteError.Code.sqlite`),
  not `constraint`. Callers that classify refusals must accept both.
- **Stale derived data needs an explicit source revision.** Each embedding stores the
  document revision it came from, and every vector query joins on it. A document edited
  after embedding is found lexically from its new text but never by its old vector, and
  a count query reports how many embeddings are stale.
- **The negative consumer fails loudly.** Without the trait the same code compiles,
  reports vector search unavailable, refuses vector columns at open, and turns vector
  SQL into an error. Lexical search, JSONB and window functions are unaffected.
- **Read-only sources refuse vector search** in every graph, as documented, even when
  the build contains SQLite-Vector.

## Read-only sources and the content-pipeline fixture

The fixture answers the two read-only use cases that a content pipeline compares
(Swift-Content-Collections #35), without owning an adapter:

1. A **resource tree**: `resources(path, kind, bytes)` holds a manifest, a schema, a
   transform and payload bytes. A range query on the path prefix lists one collection's
   files in path order, byte for byte.
2. An **ordered parameterized query**: `entries(id, collection, published, rank, data)`
   with `WHERE collection = ? ORDER BY rank, id`. The expected answer for `posts` is
   `p1, p2, p3` (a rank tie broken by id), with SQL NULL, JSON null, an absent member
   and an integer above 2^53 checked exactly.

Both run inside one `SQLiteSource.read`, so they share one snapshot and one
`meta.revision`. The same checks pass on a sealed `.immutable` file, on an
`SQLiteImage` of its bytes, and on a `.live` source. Confinement to
`resources`, `entries` and `meta` refuses the `drafts` table, writes, `randomblob`
and pragmas with `notAuthorized`.

**Revision change during a read:** the live source reads `r1`, then the owning writer
commits `r2` and deletes an entry while the read is still open (a barrier, no sleep).
The open read still sees `r1` and every row. The next read sees `r2`. Resources are
released when `read` returns and the source closes.

## Adoption proposal

For a consumer that wants this profile today:

1. Depend on `SQLiteSwift` (and `SQLiteSwiftModels` for records and live queries) with
   no trait. The graph stays Swift-SQLite only.
2. Keep the schema in the consumer: authoritative tables, generated columns with
   indexes for document filters, and derived tables (FTS5, embeddings) that store the
   source revision they were built from.
3. Make one write transaction one revision. Keep a revision row in the same
   transaction so readers and backups can name a recovery point.
4. Add the `SQLiteVector` or `SQLiteChangesets` trait only where the feature is needed.
   Accept that it switches the app to the isolated vendored engine, and handle `invalidConfiguration`
   when it is absent.
5. Publish read-only content as a sealed `.immutable` file or an `SQLiteImage`, opened
   with a confinement that names its tables.
6. Use `backup(to:)` plus `integrityCheck()` for recovery points, and rebuild derived
   indexes after a restore.

Not proposed: an automatic engine switch, an unconditional dependency on extensions,
cross-process observation (live queries see only this process's writes), or a release.

## Gaps

- The consumer has not run on iOS. The library's own test suite runs on the simulator.
- The adapter graphs always use their pins: pointing Swift-SQLite at a local path while
  an adapter names it by URL makes SwiftPM warn about an identity conflict.
- Swift-KV-SQLite requires Swift-SQLite 1.7.0 exactly. A consumer that needs another
  version has to pin a revision, as `KVAdapterGraph` does.
