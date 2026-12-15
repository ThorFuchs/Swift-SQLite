# Swift-SQLite roadmap

Status: updated 15 December 2026. **1.0.0** (stable API, model layer, public polish),
**1.1.0** (operating it on a server: backups, maintenance, observation hooks,
server bridges as traits, fault injection, migration checksums), **1.2.0** (the
model layer on the server: async live results, a resumable change stream, records
from custom SQL, `Observations`), **1.3.0** (JSON: tested SQL functions, Swift-JSON
codecs, typed JSON predicates), **1.4.0** (the RFC 8785 canonical JSON codec) and
**1.5.0** (confined read-only acquisition with `SQLiteSource` and `SQLiteConfinement`,
a rollback-store profile and durable sealed copies, for Content Collections) are
released; **1.5.1** adds complete API documentation, diagrams and stricter tests.
**1.6.0** (released) adds the image profile: a read-only source from bytes in
memory, for Content Collections' optional `ContentCollectionsSQLite` product.
Next: the remaining opt-in profiles, by consumer demand.
Original proposal: 12 November 2026. It extends the 0.1.0 scope (ADR-0004 phase C
requirements from MCP-Server) with what we learned from the Content Collections
compatibility brief of 12 November 2026. Versions are targets, not commitments.
Nothing here changes 0.1.0 defaults.

## Guiding rules

- **Opt-in profiles, stable defaults.** New behavior arrives as named profiles or
  options. An existing database or configuration never changes behavior because a
  newer version of the package added capabilities.
- **Verify, don't assume.** Every setting a profile depends on is read back after it
  is applied. A mismatch fails closed with a typed error; there is never a silent
  fallback.
- **Truthful outcomes.** The API reports only what it actually knows. "Unknown" is a
  valid, typed answer.
- **Generic primitives here, policy in consumers.** Swift-SQLite owns engine,
  connections, workers, transactions, verification and bounded reads. Consumers own
  schemas, journals, CAS tokens, leases, pins, retention and recovery policy.

## Consumers and what they need

| Consumer | Uses Swift-SQLite for | Needs most from the roadmap |
| --- | --- | --- |
| Swift-MCP-Server-Core (MCP Tasks, ADR-0004 C/D) | Durable task store, CAS transitions, exactly-once inputs | Truthful commit outcomes, operation budgets and deadlines, settings verification |
| Swift-Content-Collections (RC1, S09/S11/S15) | Generation store (rollback, `EXTRA`), read-only SQLite source | Rollback store profile, read-only source and image profiles, confinement, raw byte-exact rows, an isolated engine |
| Swift-JSON (later versioned envelope) | Canonical JSON bytes as BLOBs | Raw byte-exact rows, bounded BLOB reads, file identity (`application_id`) |
| Apps on iOS 18+ | Local persistence | Same behavior on every OS version, file protection, rollback mode where WAL sidecars are a problem |
| Server applications (Hummingbird, Vapor, MCP servers) on Linux | Persistence, queries, change feeds | Backups and maintenance, metrics and tracing, graceful shutdown, an async change feed for SSE and WebSockets |

## What we take from the Content brief

| Brief item | Decision | Why |
| --- | --- | --- |
| Three-way commit outcome (B3) | **Adopt for all consumers; 0.1.0 has the typed `commitOutcomeUnknown`** | MCP's exactly-once inputs have the same problem. A thrown `COMMIT` error does not prove non-commit |
| Settings readback, fail closed (B1) | **Adopt generally** | Also protects the WAL profile, for example against a filesystem that refuses WAL |
| Rollback-journal durable profile (`DELETE`, `EXTRA`, `fullfsync`) (B1) | **Adopt as an opt-in profile** | Single-writer stores, network-shy app containers, consumers that want no sidecar files |
| File identity on creation, fail closed on existing files (`page_size`, encoding, `auto_vacuum`, `application_id`, `user_version`) (B1) | **Adopt as a generic `SQLiteFileIdentity`** | Stops a consumer from opening the wrong file. The values are the consumer's (Content's `0x53434339` and `user_version 1` stay Content's) |
| Operation budget via progress handler, first-cause latching (C4) | **Adopt generally** | Bounded CPU per operation for every consumer; complements `sqlite3_interrupt` |
| Per-operation deadline (B2) | **Adopt generally** | Bounded wall time without the caller building timers around tasks |
| Raw, byte-exact rows (C4) | **Adopt generally** | Today TEXT decodes into Swift `String`, which repairs invalid UTF-8. Canonical-bytes consumers need exact bytes, including embedded NUL |
| Read-only source profile (`READONLY \| NOFOLLOW \| PRIVATECACHE`, no writer, no pragmas that write) (C2) | **Adopt** | Reading foreign or published databases safely is a general need |
| Immutable image via `sqlite3_deserialize(READONLY)` with explicit buffer ownership (C1) | **Adopt** | Safe inspection of untrusted or packaged databases without touching the filesystem |
| Confinement: deny-by-default authorizer through reprepare, `SQLITE_PREPARE_NO_VTAB`, defensive, `temp_store=MEMORY`, `sqlite3_limit` table (C3) | **Adopt as a `SQLiteConfinement` option** | Needed whenever SQL or database content is not fully trusted |
| Isolated, prefixed, source-identified engine on all platforms (A1–A4) | **Adopt behind a probe** (later) | Apple's system SQLite differs by OS version (iOS 18 ships an older SQLite than macOS 27) and is compiled with options that conflict with strict profiles (`DQS=3`, `THREADSAFE=2`, mmap up to 1 GiB, shared cache, `USE_URI`). One engine everywhere gives every consumer reproducible behavior |
| Source generation from Fossil sources with Tcl (A2) | **Adopt as an optional provenance mode** | Release amalgamation plus published hash stays the default; generation from a pinned check-in is offered when a consumer requires it |
| Lock-file primitive and documented VFS assumptions (B4) | **Adopt the primitive and documentation** | Companion locks are a recurring need; POSIX `fcntl` lock semantics are a common trap |
| Activity registry, generation pins, retention, GC, request journal, seal rules | **Not adopted** | Domain policy; stays in Content (and in MCP for its equivalents) |
| Content's private `CSQLite` target ownership | **Respected** | Swift-SQLite offers the engine as a vendorable closure *and* as an optional product; consumers choose |

## Path to 1.0.0

1.0.0 is a promise: no source-breaking change before 2.0.0. Everything that could
force a break lands first.

| Version | Content | Status |
| --- | --- | --- |
| 0.1.0 | Base package, MCP-Server prerequisites | released (tag `0.1.0`) |
| 0.2.0 | Commit outcomes, operation limits, raw rows, file identity, extended settings; `SQLiteError` and `SQLiteConformanceKit.Check` become extensible structs | released (tag `0.2.0`) |
| 0.9.0 | API review and freeze; community files (SECURITY, CONTRIBUTING, code of conduct, issue and PR templates); CI gates (Thread and Address Sanitizer, API-breakage check against the last tag, release build, Dependabot for actions); hosted DocC; Swift Package Index (`.spi.yml`); public README; SemVer policy; branch protection (enabled 2026-11-15); macOS CI for fork PRs on GitHub-hosted runners if available | released (tag `0.9.0`, release candidate) |
| 0.9.0 (model layer) | Opt-in model layer (`SQLiteSwiftModels`, `SQLiteSwiftModelContext`) joins the release candidate and its API freeze: record snapshots, conditional writes, a committed-change stream and observable editing handles. Decisions and gates: [MODEL-ARCHITECTURE.md](Documentation/MODEL-ARCHITECTURE.md) | released in `0.9.0` |
| 1.0.0 | Tagged with a GitHub Release once 0.9.0 has been validated by MCP-Server-Core without API changes | released (tag `1.0.0`); Core validated 0.9.0 green with only its pin changed |
| 1.1.0 | Operate it on a server: online backup, `VACUUM INTO`, integrity checks, explicit maintenance, dependency-free instrumentation hooks, public fault injection, migration checksums, FTS5 on Linux; server bridges as package traits | released (tag `1.1.0`) |
| 1.2.0 | The model layer on the server: an async live query without the main actor, a resumable change stream, `Observations` support, records from custom SQL (the Swift-JSON codec is deferred) | released (tag `1.2.0`) |
| 1.3.0 | JSON: SQLite's JSON functions tested on every platform, Swift-JSON codecs for records (trait `SwiftJSON`), typed JSON predicates with index-friendly paths | released (tag `1.3.0`) |
| 1.4.0 | Canonical JSON: `.canonicalJSON` stores RFC 8785 bytes as a BLOB for hashes and signatures (trait `SwiftJSON`, on Swift-JSON 1.10.0) | released (tag `1.4.0`) |
| 1.5.0 | Confined read-only acquisition for Content Collections: `SQLiteSource` (live WAL and immutable modes, one snapshot for several queries, finite defaults), `SQLiteConfinement` (default-deny), the rollback-store profile, and durable `vacuum(into:)`/`backup(to:)` copies with read-only integrity checks | released (tag `1.5.0`); Content's Blog fixture qualified candidate `c6137b9` on macOS and Linux ARM64 (exact 781-byte HTML) |
| 1.5.1 | Documentation and test audit: a doc comment on every public declaration (enforced by the docs build), a DocC catalog for `SQLiteSwiftTesting`, diagrams in the README and DocC, barriers instead of sleeps, time limits and tags in the tests | released (tag `1.5.1`) |
| 1.6.0 | Image profile for Content Collections (CC 1.2, SQLite files as a content format): `SQLiteImage` and `SQLiteSourceMode.image`, a read-only source from bytes via `sqlite3_deserialize(READONLY)` with an image-owned buffer, header and WAL checks, the same confinement, limits, file identity and integrity checks as file sources. CI runs platform-independent work on Linux only | released (tag `1.6.0`) |
| Later | Lock file, scheduled when a consumer needs it | by demand |
| Later | One isolated engine everywhere, gated by a probe; the modern-Swift watch list | probe first |

## Phases

### 0.1.0: acceptance candidate (PR #1) — downstream requirements done

Done after the MCP-Server downstream review (ADR-0004 phase C prerequisites):

| Change | Status |
| --- | --- |
| Truthful commit errors: `SQLiteError.commitOutcomeUnknown(_)` when `COMMIT` failed and the transaction ended; every other thrown error means "not committed" | done |
| `fullfsync` + `checkpoint_fullfsync` on by default on Apple platforms (opt-out `appleFullFSync = false`) | done |
| Read-back verification of every applied pragma (`.settingMismatch`), `effectiveSettings()` | done (subset of 0.2.0 item 2) |
| Guarded compare-and-set with typed `SQLitePredicate` and `.guardFailed(currentVersion:)` | done |
| Keyset pagination (`queryPage`) | done |
| Typed `.cantOpen` and `.ioError` (extended code); non-writable file fails at open with `.readOnly` | done |
| `close()` contract: running work finishes, waiting work gets `.closed`, threads joined before return | done (tested) |

### 0.2.0: truthful and bounded (all consumers) — done

Delivered as planned, with these refinements: the budget is named
`maxInstructions` and reported as `.instructionLimitExceeded`; the deadline is a
`timeout` that also bounds the wait for a connection; the file identity leaves
`user_version` to migrations and offers `adoptsUnmarkedFiles`; raw values can also
be bound (`executeRaw`). The originally planned items:

1. **Commit outcomes.** `SQLiteCommitOutcome<Value>` (`.committed`, `.notCommitted`,
   `.unknown`) with `writeReportingOutcome(_:)`. A documented resolution pattern: the
   consumer writes an idempotency key in the same transaction and resolves `unknown`
   with a fresh read after the original operation has stopped. A helper
   `resolveCommit(probe:)` runs that read on a fresh connection.
2. **Settings verification, extended.** 0.1.0 already reads back every pragma it
   sets (`.settingMismatch`) and reports `effectiveSettings()`. 0.2.0 adds
   `mmap_size`, limits and `PRAGMA compile_options` to the report, and applies the
   same checks to the new profiles.
3. **Operation budgets and deadlines.** `SQLiteOperationLimits` on each
   `read`/`write`: `maxVirtualMachineSteps` (progress handler every 1,000
   instructions) and `deadline`. The first cause is latched and reported as a typed
   `.budgetExceeded(.steps | .deadline | .cancelled)`. The handler is bound to the job
   token, so it can never fire for a later borrower of the connection.
4. **Raw rows.** `SQLiteRawValue` (`.null`, `.integer(Int64)`, `.real(Double)`,
   `.text(bytes: [UInt8])`, `.blob([UInt8])`) and `queryRaw(_:)`. Byte budgets count
   raw lengths. The existing `SQLiteValue` API stays.
5. **File identity.** `SQLiteFileIdentity` (`applicationID`, `pageSize`,
   `autoVacuum`, optional fixed `userVersion`): applied in one transaction when the
   file is new, checked and never rewritten otherwise.
6. **Late-interrupt proof.** A test that an interrupt or progress stop issued at the
   end of one job never affects the next job on the same connection.

Acceptance: conformance-kit checks `commitOutcome`, `settingsVerification`,
`operationBudget` and `fileIdentity`, under every existing configuration.

### 1.0.0: finish the release

- Done: MCP-Server-Core builds and passes its task-store tests and the conformance
  kit on 0.9.0, also under ThreadSanitizer, with only its version pin changed.
- Done: the developer kit is re-pinned with every release (0.2.0 for 1.0.0, 0.3.0
  for 1.1.0) and its recipes run against the tag.
- Done: the package is listed on the Swift Package Index.
- Done: build and test with the Swift 6.2 upcoming feature
  `NonisolatedNonsendingByDefault` (SE-0461); all tests pass, and CI keeps checking it.
- Done: a first benchmark baseline ([Documentation/Benchmarks.md](Documentation/Benchmarks.md)).

### 1.1.0: operate it on a server

The core is complete for storing data; this release makes it operable. Status: all
eight items are released in 1.1.0 (PRs #26–#29); the shape of items 4 and 5 is noted below.

1. **Backups.** `database.backup(to:)` over `sqlite3_backup`, in steps, with progress,
   cancellation and an operation deadline; `VACUUM INTO` for a compact snapshot.
2. **Integrity.** `integrityCheck()` and `quickCheck()` with a typed result instead of
   text rows.
3. **Explicit maintenance.** Checkpoints on request, `PRAGMA optimize`, incremental
   vacuum. All called by the consumer; the package starts no background work.
4. **Instrumentation without dependencies.** Hooks in the core for statement time,
   the wait for a connection and for locks, checkpoints and limit stops. Bridges to
   swift-log, swift-metrics, swift-distributed-tracing and swift-service-lifecycle
   (`Service` with graceful `close()`) come as package traits (SE-0450) or a small
   companion package, so the core keeps zero dependencies. Built as operation-level
   hooks (`SQLiteObserver`, called on the calling task) and the `SQLiteSwiftServer`
   module behind four traits; per-statement timing was left out as too costly.
5. **Fault injection for consumers.** The tests here inject unknown commits, busy
   locks and a full disk through internal hooks. `SQLiteSwiftTesting` makes them
   public, so consumers can test their own handling of these outcomes. Built:
   `injectFault(.commitOutcomeUnknown)`; `SQLiteFault` is extensible for more.
6. **Migration checksums.** A store table records each applied migration's hash; an
   edited shipped migration fails at open with a typed error instead of being a rule
   in the documentation.
7. **FTS5 on Linux.** Compile the vendored engine with FTS5, matching Apple's system
   SQLite, so full-text search works the same everywhere.
8. **Engine updates.** A scheduled workflow reports new SQLite releases; engine
   security fixes ship in patch releases.

Acceptance: each feature has tests on macOS and Linux, including cancellation and
deadline paths; backups are verified by opening and checking the copy.

### 1.2.0: the model layer on the server

1. **Async live query.** `store.records(_:where:)` as an `AsyncSequence` of snapshots,
   without the main actor, coalescing bursts of changes. It feeds SSE and
   WebSocket endpoints directly. Built: `SQLiteLiveRecords`.
2. **Resumable change stream.** The store's sequence is already durable. A bounded
   change log lets a consumer call `subscribe(after: sequence)` after a restart
   (a transactional outbox), with `resyncRequired` when the log no longer reaches
   back far enough. Built: `SQLiteModelStore.ChangeLog`, retention by batch count
   (open question 6).
3. **`Observations`.** Document and test model handles and live queries with
   `Observations` (SE-0475, Swift 6.2, also on Linux) for consumers outside SwiftUI.
   Done: tested and documented; no API was needed.
4. **Records from custom SQL.** `fetchAll(_:sql:_:)` maps a query's columns to a
   record by name, for joins and projections. No query builder. Built.
5. **Swift-JSON codec.** Exact JSON values as a record column, behind an opt-in trait.
   Deferred from 1.2.0; built for 1.3.0 as `SQLiteSwiftJSON` (`.jsonText`,
   `.json(T.self)`). The RFC 8785 canonical codec (`.canonicalJSON`) followed once
   Swift-JSON 1.10.0 shipped `JSONCanonicalWriter`.

Acceptance: the G4 and G5 evidence standards (barriers, no sleeps, ThreadSanitizer)
apply, plus a restart test for the resumable stream.

### Modern-Swift watch list

Adopt when stable and useful, not before:

- `~Escapable` types (SE-0446): make "a transaction never leaves its closure" a
  compile-time guarantee.
- `Span` and `RawSpan` (Swift 6.2): read BLOBs without copying.
- Exit tests in Swift Testing: real crash-and-recover tests for the conformance kit.
- A macro companion package for record descriptors, once the hand-written API has
  proven itself in use.

### 1.5.0: confined read-only acquisition (requested by Content Collections)

Requested on 29 November 2026 by Content Collections, as the consumer requirements for
1.5.0. Content Collections stays an immutable, schema-validated preparation engine.
SQLite acquisition and artifact persistence are optional integrations there, not
core dependencies, and SQLite stays off the Content Collections 1.0 critical path.
So 1.5.0 must not block Content's 1.0. Everything here is additive and opt-in, and
the core keeps zero dependencies.

What already exists and gets reused:

- connection threads, read transactions with one snapshot, `queryRaw` and
  `SQLiteRawValue`, deadlines, cancellation, instruction budgets and row and byte
  limits;
- read-only reader connections (`SQLITE_OPEN_READONLY`) and a connection authorizer
  (today it only reserves transaction control);
- `query_only`, `trusted_schema=OFF`, `synchronous=EXTRA`, `fullfsync`,
  `effectiveSettings()` with readback;
- `backup(to:)`, `vacuum(into:)`, `integrityCheck()` and `SQLiteFileIdentity`.

What is missing is a way to open a database **without** a writer, migrations or a
journal-mode change, plus a default-deny policy for what SQL may do.

1. **`SQLiteSource`: an independently opened read-only source.**
   - Opened with `READONLY | NOFOLLOW | PRIVATECACHE`. There is no writer, no
     migration, no file creation, no journal-mode conversion, no checkpoint and no
     other implicit mutation.
   - `source.read { tx throws(SQLiteError) in … }` runs several queries in **one**
     read transaction, so related collections (for example authors and tags) come
     from the same snapshot. It reuses the existing connection thread, transaction,
     raw-value, deadline, cancellation and resource-accounting code; no second
     engine path.
   - **Finite defaults are required.** A source always has a deadline, an
     instruction budget and row and byte limits, and none of them can be "unlimited".
     A consumer may tighten them or set other finite values.
   - **Two modes, stated explicitly:**
     - `.live`: read-only access to a WAL database that another process may still
       write. It needs the WAL sidecars and fails with a typed error if it can't use
       them, instead of quietly falling back.
     - `.immutable`: a standalone file that nobody changes while it is open. It must
       be in rollback mode (header bytes 18/19); there is no locking and no sidecar.
       The mode is set by the API, never by a URI the caller passes.
   - Built (#46): it reuses `SQLiteTransaction` for reads, with one connection per
     source.
2. **`SQLiteConfinement`: a reusable default-deny policy.**
   - It combines the read-only open, `SQLITE_DBCONFIG_DEFENSIVE`,
     `trusted_schema=OFF`, `query_only=ON`, `temp_store=MEMORY`, a finite
     `sqlite3_limit` table, `SQLITE_PREPARE_NO_VTAB` and an explicit authorizer.
     Every setting is read back, and a mismatch fails closed.
   - The authorizer permits only the declared query authority: reading the
     declared tables (or all tables of `main`, if declared so) and an allowlist of
     functions. It refuses writes, `ATTACH`/`DETACH`, schema changes, `PRAGMA`,
     extension loading and functions or objects that weren't declared, with a
     typed error naming the refused action.
   - It applies to preparation **and** re-preparation, since the authorizer stays on
     the connection for its lifetime. A test changes the schema from another
     connection and checks that the re-prepared statement is still refused.
   - It is used by `SQLiteSource` first, and is designed so the image profile and,
     optionally, the default profile's readers can use it later.
   - **Documentation, truthful:** which files a live or immutable open may touch
     (sidecars, temp files), where temporary storage goes, and what confinement
     does and does not protect against. It is no sandbox for a hostile process
     with file access.
   - Built (#46), with the new error code `notAuthorized`.
3. **Rollback-store profile for artifact production.** For a private single-writer
   staging database: `SQLiteConfiguration.rollbackStore(path:)` with
   `journal_mode=DELETE`, `synchronous=EXTRA`, Apple `fullfsync` where supported,
   one connection and finite busy handling. Every effective setting is verified by
   readback, with no fallback to WAL. Built, with `SQLiteConfiguration.journalMode`;
   tested with a commit fault and reopen, and a hot-journal recovery.
4. **Sealing a portable artifact: investigate, then add only what is missing.**
   Check whether `backup(to:)`, `vacuum(into:)`, `integrityCheck()` and
   `SQLiteFileIdentity` are enough to seal a self-contained, non-WAL database that
   `SQLiteSource` can open in `.immutable` mode. Questions to settle with tests:
   - Which journal mode does the copy's header record?
   - Is the copy durable, including its directory entry, before it is reported done?
   - Can the result be checked without opening it read-write?

   Answered: `vacuum(into:)` writes a rollback-mode copy (`backup(to:)` keeps the
   source's journal mode), but SQLite doesn't sync it. The missing primitive was
   durability: both copies now return only after the file and its directory entry
   are synced. `SQLiteSource.integrityCheck()` checks a sealed file without
   opening it read-write.

   Only a missing reusable primitive is added; there is no publish workflow.
   Content schema, generation metadata and publication policy stay in Content
   Collections.

**Exact values stay as they are.** `SQLiteRawValue` semantics don't change. Content
Collections owns:

- the conversion to exact Swift-JSON values;
- refusing duplicate columns;
- its BLOB and REAL policies;
- deterministic result ordering;
- generation identity.

There is no model-layer or ORM dependency.

**Acceptance:**

- Positive and negative tests for every setting, mode and refusal:
  - writes, `ATTACH`, schema change, `PRAGMA`, extension loading;
  - an undeclared table or function;
  - an authorizer denial after re-prepare;
  - a missing WAL sidecar in `.live`;
  - a WAL header in `.immutable`;
  - deadline, budget and limit stops.
- A rollback-mode commit-fault and reopen probe.
- ThreadSanitizer.
- A developer-kit recipe once released.
- **First consumer witness**, run by Content Collections against a 1.5.0 candidate
  before the tag, the way MCP-Server-Core validated 0.9.0:
  - its existing Blog fixture acquires authors and tags from SQLite in one confined
    read scope;
  - the fixture's validation, reference binding and transformation stay unchanged;
  - it produces the same prepared records and the exact 781-byte HTML;
  - the database is closed and its temporary source files are removed before
    rendering.
- **Consumer architecture review** (29 November 2026, candidate `9923f9b`): the
  architecture was accepted, with three findings to close before the tag, each now
  with a RED/GREEN witness. (A) A declared function no longer grants a table of the
  same name. (B) Identifiers and statement-cache keys compare by bytes, not by
  `String` equality. (C) Sources admit only regular files, opened without blocking.
  The durability, publication and immutable-mode wording was tightened as well.

### By demand (was 0.3.0, then 1.1.0, then 1.3.0+): image and locks

Scheduled when a consumer needs them; the 1.5.0 items above came out of this list.

1. **Image profile — 1.6.0.** Content Collections 1.2 reads SQLite files as a
   content format from bytes it has already bounded and hashed. Delivered as
   `SQLiteImage(bytes:maxBytes:)` plus `SQLiteSourceConfiguration(image:)`, so an
   image source *is* an `SQLiteSource` with the same confined read interface. The
   image owns its buffer for as long as any source uses it; SQLite never frees it.
   The qualification list as planned:
   - bounded admission (a maximum size before anything is copied);
   - `sqlite3_deserialize` with `SQLITE_DESERIALIZE_READONLY` on a fresh private
     connection;
   - strict buffer ownership: the image owns the buffer until `close()` and releases
     it on every error path;
   - a capability check where the platform SQLite lacks deserialize;
   - self-contained non-WAL semantics: header bytes 18/19 must be rollback mode.
2. **Locks and VFS.** `SQLiteLockFile`: `flock`-based, shared and exclusive,
   non-blocking with a deadline, on a separate file. Plus `Documentation/VFS.md`
   covering:
   - the unix VFS and POSIX advisory locks;
   - local filesystems only;
   - `fsync` vs `F_FULLFSYNC`;
   - why companion locks must never use the database file.

Deferred unless demanded, as Content Collections confirmed: multi-process
publication locks, custom VFS implementations, mutable snapshot stores, incremental
persistence and generalized database provider frameworks.

### Later (was 0.4.0, then 1.2.0): one isolated engine everywhere (gated by a probe)

**Probe first**, on a branch:

- a prefixed engine closure (every exported symbol renamed; `nm` inventory shows no
  unprefixed `sqlite3*` definitions);
- a coexistence executable linking the prefixed engine, system `libsqlite3` and
  `SQLiteSwift` in one process;
- macOS arm64 and Linux x86_64/arm64, debug and release;
- runtime readback of `sqlite3_sourceid`, version and compile options.

**Then, if the probe holds:**

1. **Engine selection** as a SwiftPM package trait, for example `IsolatedEngine`
   (default off). With it, Apple platforms also use the vendored engine. The compile
   options are those of the strict profile:
   - `THREADSAFE=1`, `DQS=0`, `OMIT_LOAD_EXTENSION`, `OMIT_SHARED_CACHE`;
   - `ENABLE_API_ARMOR`, `DEFAULT_FOREIGN_KEYS=1`, `DEFAULT_MEMSTATUS=0`,
     `MAX_MMAP_SIZE=0`.

   The Swift layer stays the same; only the C module behind it changes.
2. **Vendorable engine closure.** The same files, hashes, symbol inventory and
   verification script, packaged so a consumer can copy them into its own private C
   target (Content's `CSQLite`) without depending on this package.
3. **Provenance modes:**
   - the release amalgamation with the published SHA3-256 (default);
   - or generation from a pinned Fossil check-in (manifest hash, Git mirror commit,
     Tcl version, inputs and output hashes), done by an offline script and never
     during a build.

Acceptance: symbol-inventory test, coexistence test, compile-option readback per
tuple, and the full suite under the `IsolatedEngine` trait on macOS, iOS simulator
and Linux.

### Future research: optional Rust engine and richer search (uncommitted, no release target)

The current SQLite engine, stable Swift surface and verified default profiles remain
the production baseline. Neither spike is a dependency of any current release or
a commitment to ship a new engine. Run each independently on an experiment branch.

**R1 — Turso compatibility, performance and stability spike.** Investigate the
Rust-native [Turso Database](https://github.com/tursodatabase/turso), not the
libSQL C fork, as a possible *optional* second backend.

- Pin upstream source and artifacts, inventory licenses and symbols, and probe a
  minimal isolated C-ABI bridge into Swift (including coexistence with system and
  vendored SQLite). Keep the core dependency-free; evaluate a separate opt-in
  product or isolated experiment rather than changing the default graph.
- Inventory actual engine calls against the pinned Turso compatibility matrix.
  Establish whether the existing public Swift API, typed errors, synchronous
  transaction semantics, worker ownership and cancellation can remain unchanged.
  An unsupported capability or profile must fail closed; never silently switch
  engines, rewrite files or weaken guarantees.
- Exercise existing conformance fixtures against both engines: JSON/JSONB
  semantics and exact codecs, foreign keys, rollback and commit outcomes,
  migrations, persistence/reopen, read-only confinement, backup/image and
  operation budgets. Explicitly record unsupported C APIs, journaling modes,
  extensions and file-format differences; no mixed-engine concurrent opens.
- Qualify the initial bridge on macOS arm64 and Linux x86_64/arm64; only then
  consider iOS and other supported tuples. Compare equivalent workloads for
  point reads, batched writes, contention, query latency (including tail
  percentiles), memory, binary size, recovery and sustained operation. Compare
  matched durability settings; use deterministic fault tests where feasible.
- Deliver a compatibility matrix, reproducible benchmark/stability evidence
  and a go/no-go recommendation. No public backend protocol or API redesign
  until the evidence demonstrates a useful and maintainable boundary.
  The original engine remains the default regardless of spike outcome.

**R2 — Rich index/search spike.** Evaluate [Tantivy](https://github.com/quickwit-oss/tantivy)
as a Rust full-text and fuzzy-search alternative or complement to the FTS5 baseline,
independently of R1. Learn from Turso's transactional index design and investigate
whether a separately packaged index adapter can preserve SQLite as the sole
authority, with explicitly defined index freshness, recovery and rebuild semantics.

- Compare FTS5 (including prefix/trigram options where supported) and Tantivy
  on the same fixtures for tokenization, Unicode/multilingual search, typo
  tolerance, ranking, indexing latency, query latency, footprint and rebuilds.
- Explore the trade-off between a derived sidecar index and a database-backed
  index representation; do not assume cross-engine atomicity. Specify durable
  change checkpoints, crash consistency, update/delete handling and reindexing.
  Prefer reusing the existing managed change stream where its contract suffices.
- Keep relational/JSON filtering, full-text ranking and vector retrieval distinct
  capabilities with a coherent consumer-facing contract. No default dependency,
  new index format or production feature is authorized by this research entry.

## Open questions

1. **Resolved:** 0.1.0 shipped with the typed `commitOutcomeUnknown`.
2. **Engine version** for the isolated engine: SQLite 3.54.1 (current release), or
   Content's 3.55.0 pre-release candidate `43a48f77…` once released?
3. **Resolved (1.1.0):** package traits work in this repository's CI on Linux and
   macOS and keep a consumer's graph empty; see question 5.
4. **Packaging for Content:** vendored closure (no graph change) or a product
   dependency (needs Content's decision). Both are offered.
5. **Resolved (1.1.0): package traits in this repository.** Tested with Swift 6.4: a
   dependency used only by a disabled trait is neither resolved nor fetched, so the
   default graph stays empty, also for consumers of the `SQLiteSwiftServer` product.
6. **Resolved (1.2.0): by count.** `ChangeLog.retain(batches:)` (default 10,000);
   each managed write deletes batches beyond the count in its own transaction, so
   the log is bounded without background work. Retention by age can be added later
   if a consumer needs it.

## Not planned

- Domain logic: task stores, leases, generation pins, retention, GC, request journals.
- Network filesystems, custom VFSs, encryption codecs.
- Loadable extensions, shared cache, memory-mapped I/O in strict profiles.
- A required dependency on Swift-JSON (the 1.2.0 codec is an opt-in trait).
- An ORM or query builder, `await` inside transactions, multiple writers,
  automatic retries of writes, and cloud sync.
- Change detection across processes by default; at most later, as an explicitly
  weaker opt-in based on `PRAGMA data_version`.
