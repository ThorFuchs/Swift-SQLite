# Replication, historical recovery and logical changesets

Issue #71 asks which local recovery and change-transport modes a SQLiteSwift store can
rely on, and how each is verified. This page gives three separate decisions, one for
each mode, and the evidence behind them. Both experiments use disposable temporary
databases, generated data and a local destination. Neither adds a dependency,
service or credential to the shipping graph. Changesets are available behind an opt-in
trait since that evaluation; see [Using changesets](#using-changesets).

```text
cd Experiments/SessionChangesets && swift test                      # session extension
cd Experiments/SessionChangesets && swift run -c release ChangesetMemory 20000 1000
cd Experiments/Replication && swift build -c release && LITESTREAM=/path/to/litestream ./run.sh 20000 1000
```

## Decisions

| Mode | Decision | Why |
| --- | --- | --- |
| Page/WAL replication (Litestream) | **Compatible, operator-side, not shipped.** Document it as a deployment option for server stores. No dependency, no API. | Seed, interruption, reseed, deletes and restore all reproduce the source, with integrity intact, under the unchanged single writer. A current replica propagates deletes, so it isn't a recovery point by itself. |
| Historical recovery | **Keep the core `backup(to:)` plus `integrityCheck()` as the verifiable recovery point.** Retention is the application's policy. A replication tool's retained history is a second layer that the operator configures. | `backup` copies one read snapshot page by page, syncs it and removes a partial copy. Litestream's point-in-time restore brought back rows deleted after the chosen time, but only within its retention window. |
| Logical changesets (session extension) | **Available for one-way transport between stores of the same schema, behind the `SQLiteChangesets` trait. Off by default.** | Capture and apply are exact for declared, non-null primary keys, and conflicts are always reported. SQLite alone skips a missing target table silently and never captures some tables; `SQLiteSwiftChangesets` turns both into errors. Without the trait the engine's compile options are unchanged. |

Bidirectional sync isn't decided here. The outlook at the end lists what a candidate
would have to settle first.

## Inventory

- **Source authority.** One process owns the database file and its single writer.
  Readers are `query_only`. A replica, a backup or a changeset target is never a
  second authority. It is restored or rebuilt from the source.
- **Transaction boundaries.** One `write` or `writeOrRollback` closure is one SQLite
  transaction, so it is one WAL commit for replication and one session-capture unit
  for changesets. Partial transactions never reach a replica or a changeset.
- **Schema identity.** `schemaVersion()` (SQLite's schema cookie), `userVersion()`,
  `applicationID` and the migration ledger (`SQLiteMigration`, with
  `verifiesMigrationChecksums`) identify a schema. A changeset carries table names,
  column counts and primary-key flags, but no schema version, so the receiver must
  compare versions before it applies one (see schema drift below).
- **Change units.** Pages and WAL frames for replication; rows identified by primary
  key, with old and new values, for changesets; committed batches with a sequence for
  the model layer's `ChangeLog`, which remains the in-process change stream.
- **Recovery point.** A file that opens, passes `integrityCheck()` and contains every
  transaction committed before a known time or sequence. The probe below checks this
  with recomputed row checksums, an ID sum and the integrity report.

## Page/WAL replication with Litestream

`Experiments/Replication` runs a SQLiteSwift writer (`ReplicationProbe`) next to
Litestream 0.5.21 with a file replica in a temporary directory. The writer keeps its
defaults, including automatic checkpoints. Each row carries a payload checksum.
`check` pages through every row, recomputes the checksums and runs
`integrityCheck()`.

Results for 20,000 rows of 1,000 bytes (Linux x86_64, monitor interval 100 ms,
sync interval 200 ms):

| Phase | Result |
| --- | --- |
| Seed | Writing took 0.30 s; the replica restored complete 1.24 s after the last commit (0.22 s for 3,000 rows). Restored: 20,000 rows, 0 bad rows, integrity ok. |
| Interruption | `kill -9` of Litestream, 20,000 more rows and a `TRUNCATE` checkpoint while it was down, then a restart. Restored: 40,000 rows, integrity ok. |
| Deletes | The latest restore contains the delete (20,000 rows). A restore to a time before the delete returns all 40,000 rows, intact. |
| Reseed | The replica directory deleted while running. After a restart and 100 new rows, the rebuilt replica equals the source (20,100 rows). Litestream logs "LTX file is missing" once, then "replica sync recovered". |
| Space | Database 39 MiB, replica 173 MiB after the reseed, for 38 MiB of logical payload written: about 4.4 times the payload, before retention compaction. |

Conditions for using it:

- Run it beside the process that owns the database, on the same host. Never let it,
  or anything else, open a second writer.
- Keep the application's checkpoints as they are. A checkpoint while the tool was
  down didn't lose data in these runs.
- Size the destination for the write amplification above and set a retention window
  that matches the recovery promise.
- Restore into a new path, run `integrityCheck()`, then swap files while the store is
  closed. SQLiteSwift has no API that copies a live file, and this page doesn't add
  one.

## Historical recovery

A current replica follows the source, including deletes and bad writes. Historical
recovery needs retained revisions:

- **In the library:** `SQLiteDatabase.backup(to:)` writes a consistent copy of one
  read snapshot while writes continue, syncs it, and removes a partial copy on
  failure. Verify each backup with `integrityCheck()` on the new file, and keep as
  many as the retention policy names.
- **Outside the library:** a replication tool's point-in-time restore, as above,
  within its retention window.

Each is a recovery point only after it has been restored and checked. A backup that
was never opened is a hope.

## Logical changesets with the session extension

`Experiments/SessionChangesets` builds the vendored amalgamation a second time, with
`SQLITE_ENABLE_SESSION` and `SQLITE_ENABLE_PREUPDATE_HOOK`, as a separate C target.
Both flags are required. The findings below describe SQLite's own behavior; the guards in
`SQLiteSwiftChangesets` follow from them.

### Using changesets

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "<next release>", traits: ["SQLiteChangesets"])
// target dependency: .product(name: "SQLiteSwiftChangesets", package: "Swift-SQLite")

let (_, changeset) = try await source.write { tx throws(SQLiteError) in
    try tx.capturingChanges(to: ["documents"]) { () throws(SQLiteError) in
        try tx.execute("DELETE FROM documents WHERE id = ?", [.integer(id)])
    }
}
try await target.write { tx throws(SQLiteError) in try tx.apply(changeset) }
```

The trait enables `IsolatedEngine`, so Apple apps link the vendored engine instead of the
system SQLite. Without the trait both calls throw `invalidConfiguration`.

| Guard | What happens |
| --- | --- |
| A table without a key, with a key that may be NULL, a virtual or shadow table, a view | The capture throws `invalidArgument` before the closure runs |
| A schema change inside a capture | `schemaMismatch` |
| A `DELETE` without `WHERE`, prepared earlier | Captured. SQLite would clear the table without telling the session, so cached statements are dropped first |
| A table that is missing at the target, or has other columns or another key | `schemaMismatch` before anything is applied |
| A conflict | Aborts unless the caller's closure answers `.skip` or `.replace` |
| A foreign-key violation after the apply | Always refused with `changesetConflict` |
| Cascades | Not run at the target; the changeset carries them |
| Any failure while applying | The target stays as it was, also if the caller catches the error and commits |

Up to the caller: the order of changesets and applying each once, the meaning of the
schema beyond column names, triggers at the target that write to captured tables, and
`requestResync()` on a model store after an apply. `swift test --traits SQLiteChangesets
--filter SQLiteSwiftChangesetsTests` runs the tests for this list.

### What is captured (CaptureTests)

| Case | Result |
| --- | --- |
| Rowid tables, composite keys, `WITHOUT ROWID` | Inserts, updates and deletes round-trip. Several changes to one row collapse into their net effect. |
| JSON text and JSONB | Captured as text and BLOB values, applied unchanged. |
| Incremental BLOB writes (`withBlob`) | Captured as an `UPDATE` of the whole value, which applies. |
| Chunk replacement (new chunks, repointed asset, old chunks deleted) | Captured as one changeset. A replica whose foreign keys have `ON DELETE CASCADE` reports `NOTFOUND` on the already-cascaded deletes, and the apply aborts unchanged. With `SQLITE_CHANGESETAPPLY_FKNOACTION` it applies cleanly and matches the source. |
| Omitted, without an error | Tables without a primary key, rows whose key has a NULL, virtual tables and `TEMP` tables. Attaching to all tables also captures FTS5 shadow tables (`search_*`), so name the tables to capture. |
| Derived indexes | Not shipped. An external-content FTS5 index is kept up by the replica's own triggers while the changeset applies, and `rebuild` and `integrity-check` work from authoritative rows. |

### What apply does (ApplyTests)

| Case | Result |
| --- | --- |
| Oracle | A seeded random workload of inserts, updates and deletes, applied batch by batch, reconstructs exactly the state an independent Swift dictionary predicts (three seeds). |
| Replay | Every change of a duplicate changeset is reported: `CONFLICT` for inserts, `DATA` for updates, `NOTFOUND` for deletes. `OMIT` keeps the state. |
| Missing changeset | The next changesets report `NOTFOUND` and `DATA`. Never silent. |
| Foreign keys | Violations are reported once, at the end, as `FOREIGN_KEY`. `ABORT` rolls everything back. |
| Schema drift | **A table missing on the target is skipped with `SQLITE_OK` and no conflict.** Only the table filter notices it. A target column added with a default is tolerated. |
| Interruption | An aborted apply, and a `ROLLBACK` of an enclosing transaction, leave the target unchanged. |
| Observation | Applied changes are ordinary writes: triggers fire and the update hook sees rowid tables. `WITHOUT ROWID` tables don't call the update hook, so observers must not rely on it for those. |
| Streaming | A 5,000-row changeset over 5 MB applies through 4 KiB stream parts and equals the one-shot result. |

### Memory (ChangesetMemory)

| Workload | Session while capturing | Changeset | SQLite heap peak during apply |
| --- | --- | --- | --- |
| 20,000 inserts of 1,000 B | 1.4 MiB | 19.3 MiB | 2.0 MiB (one-shot and streaming) |
| 100,000 inserts of 1,000 B | 6.6 MiB | 96.7 MiB | 2.0 MiB |
| 20,000 updates of 1,000 B | 20.5 MiB | 38.5 MiB | not measured |

Applying is bounded. Capturing updates keeps every old value, so capture memory grows
with the size of the rows touched. Keep capture units small.

### Blockers and guard rails

A mode that misses a mutation without saying so is blocked until a guard covers it.
`SQLiteSwiftChangesets` covers these:

1. **Missing tables are skipped silently.** The receiver must compare the schema
   version first and pass a table filter that fails on any unknown table.
2. **Uncaptured tables.** Every table that is transported needs a declared, non-null
   primary key. Virtual and `TEMP` tables are never transported; derived indexes are
   rebuilt on the receiver.
3. **Cascades.** Apply with `SQLITE_CHANGESETAPPLY_FKNOACTION` when the source's
   cascades are already in the changeset.
4. **Conflicts are never resolved by default.** A conflict handler must decide
   explicitly. Last-write-wins isn't a default.

## Bidirectional outlook (not evaluated)

Candidates such as SQLite-Sync and Turso Sync weren't run. Before any of them is
considered, a proposal must settle:

- **Causality:** a per-device sequence or version vector on every change, so that
  replay, duplicates and gaps are detected the way the session extension detects
  them locally.
- **Conflict policy per table:** reject, merge by field or keep both, chosen
  explicitly. No last-write-wins default.
- **Constraints:** unique and foreign-key constraints checked after the merge, with
  the whole batch rolled back on failure.
- **Offline deletes:** tombstones with a retention period longer than the longest
  offline period, or a resync when a device returns later than that.
- **Schema compatibility:** a schema version in every batch, and a refusal to merge
  across versions.
- **Shipping graph:** no sync dependency, service or credential in the default
  products. Any engine option it needs is an owner decision.
