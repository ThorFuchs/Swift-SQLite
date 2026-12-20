# Bounded BLOB and chunked asset I/O

Issue #70 asks how an application can keep assets (images, documents, media)
inside SQLite with bounded memory. This page answers it with two tools: a
transaction-scoped incremental BLOB handle in the core, and a chunk-row pattern
that lives entirely in the application's schema. Nothing raises a default limit,
writes payloads to sidecar files or adds an application schema to the core.

```text
swift test --filter "IncrementalBlobTests|ChunkedAssetTests"
cd Experiments/AssetIO && swift run -c release AssetIO /tmp 64     # measurements
```

## The row limit stays

`SQLiteLimits.hardMaxResultBytes` (default 16 MiB) is also applied as
`SQLITE_LIMIT_LENGTH`. A value or row above it fails with `tooBig`, `zeroblob(n)`
included, and a bound value above it fails with `resultTooLarge` before SQLite
sees it. Incremental I/O doesn't lift this limit. It bounds memory, not size.

## Incremental BLOB handles

`SQLiteTransaction.withBlob(table:column:rowID:writable:_:)` opens one BLOB or TEXT
value of a rowid table and passes a `SQLiteBlob` to a closure. The handle reads or
overwrites ranges with `read(at:count:)`, `read(at:into:)` (caller-owned buffer, no
allocation) and `write(_:at:)`.

| Property | Behaviour (tested) |
| --- | --- |
| Scope | The handle closes when the closure returns. Using it later throws `misuse`. It isn't `Sendable`, so it can't leave the transaction's closure or thread. The transaction commits normally afterwards. |
| Size | Fixed by the value. Reserve it with `zeroblob(n)`, then fill it in parts. A range past the end, a negative offset or an overflowing range throws `invalidArgument`. Zero-length ranges and reads at the end are fine. |
| Columns | BLOB or TEXT (TEXT as its bytes). A NULL value or a missing row returns `nil` without running the closure. INTEGER and REAL values throw `typeMismatch`. SQLite refuses `WITHOUT ROWID` tables, and writable handles on indexed columns. |
| Read or write | A writable handle needs a write transaction, otherwise `readOnly`. |
| Expiry | An `UPDATE` or `DELETE` of the row in the same transaction expires the handle. The next call throws `blobExpired`. Open a new handle to see the new value. |
| Snapshot | A reader's handle keeps its snapshot while the writer commits. |
| Atomicity | Handle writes commit or roll back with their transaction, including `writeOrRollback`. |
| Interruption | Each call first checks cancellation, the deadline and the instruction budget. One call is not interrupted midway, so the caller's part size bounds the latency. |

Use it to serve ranges of a value up to the row limit, or to fill a value from parts
without building it in memory first.

## Chunk rows for larger or unknown sizes

`Tests/SQLiteSwiftTests/ChunkedAssetTests.swift` holds a complete, small store
(`ChunkedAssets`). Its schema belongs to the application:

```sql
CREATE TABLE uploads (id INTEGER PRIMARY KEY, started_at INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'staging' CHECK (state IN ('staging', 'published')));
CREATE TABLE chunks (id INTEGER PRIMARY KEY,
    upload_id INTEGER NOT NULL REFERENCES uploads(id) ON DELETE CASCADE,
    seq INTEGER NOT NULL, offset INTEGER NOT NULL, data BLOB NOT NULL,
    UNIQUE (upload_id, seq));
CREATE TRIGGER chunks_are_immutable BEFORE UPDATE ON chunks
BEGIN SELECT RAISE(ABORT, 'chunks are immutable'); END;
CREATE TABLE assets (name TEXT PRIMARY KEY, upload_id INTEGER NOT NULL UNIQUE REFERENCES uploads(id),
    length INTEGER NOT NULL, digest BLOB NOT NULL CHECK (length(digest) = 32));
```

1. **Stage.** Each chunk is appended in its own short write transaction. The
   producer's I/O (network, file, encoder) happens before that transaction, never
   inside it. An append checks that the upload is still staging and that the
   sequence and offset continue exactly, so a retry or a race can't leave a gap or
   a duplicate.
2. **Resume.** After a crash or restart, `count(*)` and `sum(length(data))` of the
   committed chunks give the next sequence and offset. Only whole chunks are ever
   committed.
3. **Verify.** One read snapshot recomputes the length and the SHA-256 digest,
   reading each chunk through a BLOB handle in 16–64 KiB parts. Chunks are
   immutable, so verified bytes can't change afterwards.
4. **Publish.** One short write transaction checks that the upload is still
   staging, with the same chunk count and length as verified. It then inserts the
   `assets` row and marks the upload published. Readers see all of the asset or
   none of it.
5. **Read.** The public path starts from `assets`, so staged chunks are never
   reachable. A range reads only the chunks it covers, each through a BLOB handle.
6. **Clean up.** Deleting uploads still staging that started before a cutoff
   removes their chunks through `ON DELETE CASCADE`.

**Chunk size.** Keep chunks well below the row limit after row overhead. The tests
use 48 KiB chunks under a 64 KiB limit. The measurements below use 256 KiB and
1 MiB chunks under the default 16 MiB limit. Larger chunks mean fewer rows and
transactions; smaller chunks mean less work for each random read and for each
retried append.

Tested: an object of unknown size over the row limit, with uneven producer pieces;
200 random ranges compared with independently generated bytes; no partial content
visible while writing; resume after reopen; a wrong digest, a wrong length, a gap
and a change after verification each refused; immutable chunks; abandoned staging
removed while fresh staging and published assets stay; a cancelled writer
(`interrupted`, whole chunks only, then resumed); and a full disk
(`max_page_count`) that fails one chunk with `full`, keeps the committed chunks
and then resumes.

## Measurements

`Experiments/AssetIO` runs in release mode with one asset. It refuses to run when
the target directory has less free space than its disk budget (three times the
asset size plus 64 MiB by default). Linux x86_64 cloud container, Ubuntu 24.04,
Swift 6.4.2, vendored SQLite 3.54.1, default configuration (WAL, `synchronous=FULL`):

| Asset | Chunk | Stage | Verify (SHA-256) | Random 64 KiB range | Peak RSS | WAL peak |
| --- | --- | --- | --- | --- | --- | --- |
| 64 MiB | 1 MiB | 84 MiB/s | 155 MiB/s | p50 0.49 ms, p99 1.15 ms | 30 MiB | 4 MiB |
| 64 MiB | 256 KiB | 71 MiB/s | 154 MiB/s | p50 0.28 ms, p99 1.09 ms | 27 MiB | 4 MiB |
| 1 GiB | 1 MiB | 80 MiB/s | 150 MiB/s | p50 0.96 ms, p99 1.91 ms | 30 MiB | 4 MiB |

- Peak RSS doesn't grow with the asset. Staging holds one chunk, and
  verification holds one 64 KiB buffer.
- Staging is bound by one durable commit per chunk. Several chunks per transaction
  raise throughput, at the price of a longer writer hold.
- The WAL stays at the auto-checkpoint size (about 4 MiB) because each chunk
  commits on its own. A final `checkpoint(.truncate)` then has no frames left and
  takes under 10 ms.
- Verification throughput here is the test's portable SHA-256, not SQLite.
- One 15 MiB value written through a handle in 1 MiB parts takes 0.06–0.07 s.

These are single-machine numbers. Tens of GB per collection are a planning target
only: storage, `VACUUM` time and backups need their own budget.

## Changes for logical change capture

Capture asset changes as row mutations of the application's tables:

| Event | Mutations |
| --- | --- |
| Begin upload | `INSERT uploads` |
| Append chunk | `INSERT chunks` (never updated afterwards) |
| Publish | `INSERT assets` and `UPDATE uploads SET state = 'published'`, in one transaction |
| Abandon | `DELETE uploads` and the cascaded `DELETE chunks` |
| Replace an asset | A new upload, then one transaction that points `assets.upload_id` at it, then the old upload deleted |

Fill a value through a handle only while it is unpublished, or treat a value
written through a handle as replaced. In-place handle writes don't show which
bytes changed.

## Recommendation

- Up to the row limit, store a value in one row. Read it with `readBlob`, or with
  `withBlob` for ranges.
- Above it, or when the size is unknown, use immutable chunk rows of 256 KiB to
  1 MiB with staging, verification and an atomic publish.
- Keep the default limits. The current `readBlob` and image contracts are
  unchanged.
