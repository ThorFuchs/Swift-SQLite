# Benchmarks

A small, dependency-free suite in [`Benchmarks/`](../Benchmarks) (a separate package,
so the library's dependency graph stays empty). Run it with:

```sh
Scripts/run-benchmarks.sh > result.json
```

Each case opens a fresh file database with the default configuration (WAL, one
writer and four readers, `synchronous=FULL`, and on Apple platforms `F_FULLFSYNC`),
runs one warm-up and five measured rounds, and reports the median, minimum and
maximum. Compare runs on the same machine and storage only.

## Baseline for 1.0.0

Recorded 15 November 2026 on an Apple M1 Max (10 cores, 32 GB, internal SSD),
macOS 27.3, Swift 6.4.2, release build. Raw data:
[2026-11-15-m1-max-macos-27.3.json](../Benchmarks/Baselines/2026-11-15-m1-max-macos-27.3.json).

| Case | Operations | Median | Throughput |
| --- | --- | --- | --- |
| Durable single-row transactions (insert, commit each) | 500 | 251 ms | ~2,000 commits/s |
| Rows inserted in one transaction | 50,000 | 90 ms | ~555,000 rows/s |
| Point reads, one read transaction each, 8 concurrent tasks | 20,000 | 224 ms | ~89,000 reads/s |
| Keyset scan, 500 rows per page | 10,000 | 3.8 ms | ~2.6 million rows/s |
| Compare-and-set updates, one transaction each | 500 | 158 ms | ~3,200 updates/s |
| Model layer: managed batches of 10 inserts through a store | 2,000 | 116 ms | ~17,000 records/s |

## Reading the numbers

- **Commits are bound by the disk's flush.** Every single-row transaction waits for
  a durable `COMMIT`. These cases vary most between runs (in one round the slowest
  was three times the median) and between machines. Batch work into fewer
  transactions when throughput matters; `synchronous=NORMAL` is an explicit opt-in
  that trades durability of the last transactions for speed.
- **Work inside a transaction is cheap.** Bound statements come from the statement
  cache; the bulk insert shows the cost per row without the flush.
- **Reads scale over the reader pool.** Each point read is its own snapshot
  transaction on a reader thread.
- The model layer adds a sequence update, the existence check and a read-back per
  record, and still commits each batch once.

These numbers are a reference for regressions, not a guarantee.

## Default engine and `IsolatedEngine`

`Scripts/compare_engines.py --output DIR` builds the suite with the platform's default
engine and with the [`IsolatedEngine` trait](IsolatedEngine.md), and compares build time,
size, memory and latency in alternating runs. The "Engine comparison" workflow runs it on
Linux and macOS.

Linux x86_64 (4 virtual CPUs, Swift 6.4.2). Latency is the median of five runs, with the
range in parentheses:

| | default engine | `IsolatedEngine` |
| --- | --- | --- |
| Clean debug build | 9.5 s | 10.7 s |
| Stripped debug executable | 3.99 MiB | 3.99 MiB |
| Clean release build | 28.5 s | 28.1 s |
| Stripped release executable | 1.92 MiB | 1.92 MiB |
| Peak memory of the benchmarks | 32.6 MiB | 32.6 MiB |
| write: 500 single-row transactions | 233.5 ms (205.3–278.6) | 214.6 ms (172.6–254.0) |
| write: 50,000 rows in one transaction | 103.2 ms (98.2–116.6) | 104.0 ms (93.1–114.4) |
| read: 20,000 point reads, 8 tasks | 366.7 ms (350.4–381.6) | 366.6 ms (340.5–378.7) |
| read: keyset scan of 10,000 rows | 13.8 ms (10.9–14.0) | 13.1 ms (11.9–15.0) |
| write: 500 compare-and-set updates | 236.4 ms (220.3–259.2) | 230.6 ms (211.2–256.1) |
| model: 200 batches of 10 inserts | 216.2 ms (186.8–245.6) | 226.0 ms (205.0–300.4) |

On Linux both columns are the same engine with the same options, so only the symbol
names differ. Size and memory are equal, and the latency ranges overlap.

Linux arm64 (GitHub-hosted, 4 CPUs, Swift 6.4) shows the same picture:

| | default engine | `IsolatedEngine` |
| --- | --- | --- |
| Clean debug build | 8.5 s | 9.0 s |
| Stripped debug executable | 4.00 MiB | 4.00 MiB |
| Clean release build | 25.0 s | 24.5 s |
| Stripped release executable | 1.88 MiB | 1.88 MiB |
| Peak memory of the benchmarks | 31.3 MiB | 31.4 MiB |
| write: 500 single-row transactions | 157.2 ms (151.0–176.3) | 157.9 ms (149.5–162.2) |
| write: 50,000 rows in one transaction | 163.6 ms (163.0–164.8) | 164.1 ms (163.8–164.6) |
| read: 20,000 point reads, 8 tasks | 215.0 ms (206.2–222.8) | 208.5 ms (203.5–214.8) |
| read: keyset scan of 10,000 rows | 7.7 ms (7.6–8.3) | 7.5 ms (7.2–7.7) |
| write: 500 compare-and-set updates | 169.8 ms (160.5–177.4) | 165.5 ms (155.8–178.3) |
| model: 200 batches of 10 inserts | 141.7 ms (137.0–145.7) | 138.1 ms (131.9–145.4) |

macOS arm64 (GitHub-hosted virtual machine with 3 CPUs, macOS 27.0.1, Swift 6.4.2). Here
the default engine is the system SQLite:

| | default engine | `IsolatedEngine` |
| --- | --- | --- |
| Clean debug build | 23.0 s | 19.9 s |
| Stripped debug executable | 1.32 MiB | 2.72 MiB |
| Clean release build | 31.3 s | 39.5 s |
| Stripped release executable | 0.81 MiB | 1.72 MiB |
| Peak memory of the benchmarks | 24.6 MiB | 22.1 MiB |
| write: 500 single-row transactions | 606.2 ms (523.8–1009.1) | 628.7 ms (503.4–844.1) |
| write: 50,000 rows in one transaction | 180.3 ms (120.6–230.6) | 153.8 ms (115.7–175.6) |
| read: 20,000 point reads, 8 tasks | 348.5 ms (283.8–399.0) | 283.0 ms (253.3–381.2) |
| read: keyset scan of 10,000 rows | 5.8 ms (4.8–8.4) | 6.8 ms (6.0–8.0) |
| write: 500 compare-and-set updates | 704.4 ms (523.0–756.0) | 623.7 ms (582.1–848.9) |
| model: 200 batches of 10 inserts | 351.6 ms (331.0–362.7) | 309.2 ms (288.3–498.5) |

The trait adds the engine to the app: 0.9 MiB in release, 1.4 MiB in debug, and a longer
clean release build. Peak memory is similar and the latency ranges overlap in every
case. Timings on this shared virtual machine vary a lot between runs, so they rule out a
large difference, not a small one. iOS size and latency are not measured.
