# Vector spike

Architecture spike for Swift-SQLite 2.0, not part of the library or its CI gates.
Question: which vector extension fits "one pinned engine everywhere" best,
[sqlite-vec](https://github.com/asg017/sqlite-vec) or
[SQLite-Vector](https://github.com/sqliteai/sqlite-vector)?

The package compiles the repository's pinned, unmodified amalgamation
(`Sources/CSQLiteSwift/sqlite3.c`, 3.54.1) on every platform, Apple included, and
registers both extensions statically with `sqlite3_auto_extension`
(`SQLITE_OMIT_LOAD_EXTENSION` stays on).

| Vendored | Version | Source | License |
| --- | --- | --- | --- |
| sqlite-vec | v0.1.9 (31 March 2026) | release amalgamation `sqlite-vec-0.1.9-amalgamation.tar.gz` | Apache-2.0 or MIT |
| SQLite-Vector | 1.2.0 (commit 2c472d4, 30 November 2026) | `src/` and `libs/fp16` of the repository | Apache-2.0 |

`sqlite3ext.h` comes from SQLite-Vector's `libs/`; with `SQLITE_CORE` it only
supplies declarations.

## What it measures

A clustered corpus (64 topics, unit vectors, deterministic SplitMix64 seed 42) with
a text body per document. For each engine: setup time, extra file size, query
latency p50/p95 and recall@10 against an exact scan in Swift. Then a hybrid query:
FTS5 `bm25` and vector KNN fused by reciprocal rank fusion in one statement.

Engines: a Swift SQL function (`swift_cosine`, works on any SQLite); sqlite-vec
`vec0` float32, int8 and binary with a float32 rescore of the best 10·k (all brute
force); SQLite-Vector full scan float32 and quantized scans (int8, TurboQuant 4 bit).
Results of the runs are in `Results/`.

```sh
cd Experiments/VectorSpike
swift build -c release
.build/release/VectorSpike --n 100000 --dim 768 --queries 100 --out results.json
```

The workflow `.github/workflows/vector-spike.yml` runs it on hosted macOS arm64
and Linux arm64 when the spike branch changes.

Not measured here: sqlite-vec's ANN indexes (DiskANN, IVF, rescore), which exist
only in the 0.1.10 alpha releases; prefixed engine symbols for coexistence with
Apple's system SQLite in one process.
