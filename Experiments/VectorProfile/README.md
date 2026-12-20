# Vector profile (V1, step 1)

An experiment for #66. It is not part of the library, its products or its default
CI gates. Question: can SQLite-Vector be registered statically, connection by
connection, on the repository's pinned engine, isolated from other connections
and from any other SQLite in the process? And do exact, filtered and hybrid
rankings hold against an independent reference?

## Build

- The repository's pinned, unmodified amalgamation (`Sources/CSQLiteSwift/sqlite3.c`,
  3.54.1) compiled with the `IsolatedEngine` prefix map
  (`Sources/CSQLiteSwiftIsolated/isolated_prefix.h`), on every platform.
- SQLite-Vector 1.2.0 at the commit the earlier vector spike measured, vendored
  unmodified (PROVENANCE.md, `Scripts/verify-vendor.sh`). Each file is compiled
  through a shim that includes the same prefix map and defines `SQLITE_CORE`. So
  the extension calls `sqliteswift_sqlite3_*` directly, has no API routine table,
  and its entry point is `sqliteswift_sqlite3_vector_init`.
- `SQLITE_OMIT_LOAD_EXTENSION` stays on. There is no `sqlite3_auto_extension`: the
  probe calls the initializer on chosen connections only.
- No `unsafeFlags`, the constraint the root package has. The AVX2 and AVX-512
  kernels therefore compile empty; the extension reports `SSE2` on x86_64 and
  `NEON` on arm64.

```sh
cd Experiments/VectorProfile
Scripts/verify-vendor.sh
swift build -c release
.build/release/VectorProbe --n 10000 --dim 384 --queries 50 --out report.json
Scripts/inventory.sh
```

The probe uses a deterministic corpus: SplitMix64 with seed 42, 32 topics, unit
vectors and a short text body per row. Rows are relational with JSONB metadata
(`tier`, about 1% `gold`), an external-content FTS5 index and FLOAT32 embeddings.
It prints a JSON report (`swift-sqlite.vector-profile` v1) and exits 1 on a failed
check. Results it only records are marked `observed`.

## Results (Linux x86_64, Swift 6.4.2, release, SSE2 backend)

| Check | 2,000 × 64 | 10,000 × 384 | 10,000 × 768 |
| --- | --- | --- | --- |
| Exact top-10 recall (`vector_full_scan`) vs Swift exact cosine | 1.0 | 1.0 | 1.0 |
| Query p50 / p95 | 1.2 / 1.4 ms (debug) | 7.2 / 8.1 ms | 12.0 / 14.3 ms |
| Setup (insert, FTS, `vector_init`) | 0.11 s | 0.23 s | 0.24 s |
| Selective filter, hits over all queries: global top-10 then filter / filtered streaming scan | 0 / 200 | 2 / 500 | 3 / 500 |
| Filtered streaming scan equals the exact reference over eligible rows | yes | yes | yes |
| Hybrid RRF equals the Swift fusion of the same inputs; scoped hybrid stays in scope | yes | yes | yes |
| Database size / max RSS | – | 20.9 MB / 43 MB | 41.4 MB / 59 MB |

These checks pass on every size:

- **Scoped registration.** An unregistered connection to the same file gets `no such function: vector_version` and `no such table: vector_full_scan`. `load_extension` does not exist. Registering twice is a no-op.
- **Coexistence.** The system SQLite 3.45.1, loaded next to the engine, cannot see `vector_version` and keeps its own symbols.
- **Mutation.** Vectors written inside a rolled-back transaction disappear from the scan, and deleted rows are no longer returned.
- **Hybrid ranking.** The fusion is defined explicitly: reciprocal rank fusion with constant 60 over the best 50 of each list, ties broken by id. The lexical order is SQLite's `bm25` (not reimplemented); the vector order comes from an independent exact Swift scan.

## Findings that shape integration

1. **Registration writes the schema.** `sqlite3_vector_init` runs
   `CREATE TABLE IF NOT EXISTS _sqliteai_vector` on every connection it registers.
   - On a `query_only` or read-only connection it fails (`attempt to write a readonly database`) unless the table already exists. This affects SQLiteSwift readers, read-only sources and sealed images.
   - Integration would have to create the table in a migration on the writer before any reader registers, or keep vector search writer-only.
2. **No storage validation.** Rows that are too short, too long, NULL, NaN, infinite, zero-norm or text are all stored. The scan then skips some silently and reads others wrongly:
   - a 5-float row in a 4-dimension column scores like the valid row (distance 0);
   - a zero-norm row scores 1.0;
   - NaN, infinite, short, NULL and text rows are absent from results without an error.

   Query vectors of the wrong size or NULL are refused with clear errors. Schemas must enforce `length(emb) = 4 * dimension` and finite values themselves, for example with a CHECK and a validating writer.
3. **Global top-k then filter loses hits.** With a ~1% filter, filtering the
   global top-10 afterwards found 0–3 of the 200–500 valid hits. Filtered search
   must use the streaming form (`vector_full_scan` without `k`, then `WHERE`,
   `ORDER BY distance, id`, `LIMIT`), which matched the exact reference everywhere.
4. **Symbols.** All `sqlite3*` symbols are prefixed. The extension still exports
   85 unprefixed helpers (`dispatch_distance_table`, `float32_distance_*`,
   `vector_context_*`, …; `Scripts/inventory.sh`). They would collide with a second
   static copy of SQLite-Vector in the same link. Shipping needs a generated prefix
   map for them too, like the engine's.
5. **SIMD.** Without `unsafeFlags` only SSE2/NEON are available. AVX2/AVX-512 would
   need per-file ISA flags. That means either a different packaging (an Experiments
   or consumer target) or upstream `__attribute__((target))` dispatch; patching the
   vendored code is out of scope.
6. **Licences.** SQLite-Vector is Apache-2.0, like this package. Its `fp16` headers
   come from FP16 (MIT) without the license text, so shipping would add an MIT notice
   to THIRD_PARTY_NOTICES.md.

## Remedies for findings 1–3 (checked by the probe)

None of the three is a showstopper. Each has a remedy the probe verifies (`remedy.*` checks).

| Finding | Cause (in the vendored source) | Remedy | Verified |
| --- | --- | --- | --- |
| 1. Registration fails on readers | `sqlite3_vector_init` runs `CREATE TABLE IF NOT EXISTS _sqliteai_vector`. `vector_init` itself only fills a per-connection, in-memory context and reads that table. Only `vector_quantize` writes metadata (`REPLACE INTO _sqliteai_vector`). | The writer creates the table once, in a migration (`vector_init` on the writer). Readers then register and call `vector_init` on each connection; neither writes. Registration runs before the connection's authorizer, as trusted setup, because the authorizer is consulted for `CREATE TABLE IF NOT EXISTS` even when the table exists. Quantization stays writer-only. Files without the table (sealed images, foreign files) refuse vector search instead of being written to. | `remedy.reader_after_writer_table`: query-only reader registers, initializes and returns the exact top-10; writes are still refused. `remedy.register_before_authorizer`: registration under a write-denying authorizer fails (`not authorized`); registered first, scans work under it and `vector_quantize` is refused. |
| 2. Broken vectors stored | The extension never validates stored rows; it validates only query vectors. `vector_as_f32` accepts `nan` and overflow to infinity (`strtod`). | A pure-SQL `CHECK (typeof(emb) = 'blob' AND length(emb) = 4 * dimension)` on a `STRICT` table refuses short, long, NULL and text rows. Finiteness and zero norm cannot be read from BLOB bits in SQL. They go to the writer: SQLiteSwift would accept embeddings only as a typed value that checks dimension, finiteness and norm before binding. | `remedy.storage_check`: short, long, NULL and text are refused; NaN, infinity and zero norm pass the CHECK and need the writer. `vector_as_f32('[nan,…]')` yields a 16-byte BLOB. |
| 3. Global top-k then filter loses hits | Inherent to top-k: the filter runs after the k rows are chosen. | Put the filter into the scan statement: streaming `vector_full_scan` (no `k`), then `WHERE`, `ORDER BY distance, id`, `LIMIT`. It is exact. It still computes every distance, because the virtual table takes no rowid constraint, so it costs about one full scan. For very selective scopes on large tables, a per-scope table with its own `vector_init` avoids the wasted work. | `rank.selective_filter` (matches the exact reference); `remedy.filtered_scan_cost` (p50, Linux x86_64 SSE2): 10k × 384 7.9 ms vs 5.7 ms global; 10k × 768 13.3 vs 11.1 ms; 100k × 384 86.8 vs 66.2 ms. |

## Go / hold

| Profile | Verdict | Why |
| --- | --- | --- |
| Static per-connection registration on the prefixed engine (Linux x86_64, SSE2) | go | All scope, coexistence, ranking and mutation checks pass |
| Readers and confined/read-only sources | go with remedy | Writer migration creates the metadata table; readers register before their authorizer (remedy 1) |
| Shipping in SQLiteSwift | hold | Needs a per-connection registration design, a prefix map for the extension's helpers (finding 4), the MIT notice (finding 6) and an owner decision |
| Static per-connection registration on the prefixed engine (macOS arm64, NEON) | go | Same checks pass on the hosted macos-26 runner; system SQLite 3.51.0 co-resident; 10,000 × 384 recall 1.0, p50/p95 9.1/15.8 ms; 84 unprefixed helpers (no SSE2 file symbols) |
| Quantized scans, snapshots, cancellation, memory bounds, 100k+ rows | not yet measured | Next V1 steps |
