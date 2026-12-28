# Changelog

## Unreleased

## 1.9.2 — 2026-12-28

Fixes a database that could stop answering when a waiting task was cancelled.
The API is unchanged from 1.9.1.

### Fixed

- A database could stop answering for good when a task was cancelled at the moment its
  turn for a connection came. The pool woke waiting tasks while it held its own lock, and
  the cancellation handler of the same task waited for that lock. Many short reads that
  are cancelled early, such as those of cells in a fast scrolling list, could trigger it.
- A new release now updates the documentation website by itself.

## 1.9.1 — 2026-12-28

Fixes a connection that could stay inside a transaction after a cancelled write.
The API is unchanged from 1.9.0.

### Fixed

- A late cancellation could interrupt rollback and leave the connection inside a
  transaction. Protect transaction cleanup so the next operation can start normally.

### Documentation

- A [documentation website](https://thorfuchs.github.io/Swift-SQLite/) with guides, examples and the API
  reference of every module.

## 1.9.0 — 2026-12-25

New is one search over words, parts of words, typing errors and meaning, with typed
filters. Changesets are a new opt-in. The Swift API has no breaking change from 1.8.0.

### Added

- `SQLiteSwiftChangesets`, switched on by the new `SQLiteChangesets` trait: capture the
  row changes of a write with `SQLiteTransaction.capturingChanges(to:maxBytes:_:)` and
  apply them to another store with `apply(_:onConflict:)`. It uses SQLite's session
  extension, compiled into the prefixed engine only with the trait, which is off by
  default and enables `IsolatedEngine`. Tables that SQLite would leave out silently,
  schema differences and foreign-key violations are errors. Conflicts abort unless a
  closure decides otherwise. See Documentation/RecoveryAndChangesets.md.
- `SQLiteError.Code.changesetConflict`.
- `SQLiteSwiftSearch`, a product without trait or dependency: full-text search with one
  request for words, beginnings and parts of words, typing errors (`datenbnak` finds
  `Datenbank`) and other spellings (`Strasse` finds `Straße`, and with
  `SQLiteSearchFolding.german` `Mueller` finds `Müller`). `createSearchIndex(_:)` sets up
  an FTS5 index that triggers keep current. `SQLiteSearcher` returns records or chosen
  columns with the kind of match, snippets and suggestions. Filters are `#Predicate` or
  `SQLitePredicate` and apply before the limit. With the trait `SQLiteVector`, a request
  can also search by meaning; both orders are combined by reciprocal rank fusion.
- `SQLiteSwiftModels`: `SQLitePredicate(_:)` translates a Foundation `#Predicate` over a
  `SQLiteFilterableRecord` to SQL. What it can't translate is an error.
- `SQLitePredicate.exists(_:path:)`, `.missing(_:path:)` and `.hasType(_:path:_:)` tell a
  missing JSON value from `null` and `true` from `1`. JSON paths accept quoted names
  (`$."any name"`).

### Changed

- `SQLiteVector` trait: SQLite-Vector's quantized search (`vector_quantize*`) now fails
  with an error. It could return stale or wrong results without one. Use
  `vector_full_scan`, which is exact; see Documentation/VectorSearch.md.

### Fixed

- `SQLiteVector` trait: opening a connection while another one searched was a data race
  in SQLite-Vector's setup. Both wrote or read the same pointer value, so results were
  not affected.

## 1.8.0 — 2026-12-24

The `SwiftJSON` trait accepts Swift-JSON 2.x, so an app can use it together with the
newest releases of the other platform packages. New are incremental BLOB I/O, live
projections, the isolated engine and exact vector search. The Swift API has no
breaking change from 1.7.0.

### Added

- The vendored engine (Linux, and every platform under `IsolatedEngine`) is now
  compiled with `SQLITE_ENABLE_MATH_FUNCTIONS` (`sqrt`, `pow`, `ln`, `pi`, ...),
  `SQLITE_ENABLE_PERCENTILE` (`median`, `percentile`, `percentile_cont`,
  `percentile_disc`) and `SQLITE_ENABLE_RTREE` (`rtree` and `rtree_i32` virtual
  tables). The capability report gains `mathFunctions` and `percentile` probes, and
  `rtree` now runs a range query. Apple's system SQLite is unchanged.

- `SQLiteTransaction.withBlob(table:column:rowID:writable:_:)` and `SQLiteBlob`:
  transaction-scoped incremental BLOB I/O. Read ranges (also into a caller-owned
  buffer) or overwrite ranges of a value after `zeroblob(n)`, without loading it
  whole. The handle closes when the closure returns. Its size is fixed. It checks
  cancellation and limits on every call. A changed row expires it with the new
  `SQLiteError.Code.blobExpired`. Values stay bounded by `hardMaxResultBytes`;
  Documentation/AssetIO.md shows the chunk-row pattern for larger assets.
- `SQLiteModelStore.projection(reading:limits:bufferSize:_:)` and
  `SQLiteLiveProjection`: an asynchronous sequence that follows a read-only
  projection of any shape (joins, aggregates, windows, search ranks). The caller
  declares the SQL, mapping and the tables it reads; each element is a
  `SQLiteProjectionSnapshot` with the value and the store sequence it was read at.
  Bursts become one read, writes to other tables cause none, equal results are
  skipped, and a full buffer or unknown commit outcome leads to a fresh read.
- `SQLiteModelStore.requestResync()`: asks every subscriber, live records and live
  projections to read a fresh snapshot after writes the store can't see (raw SQL,
  another instance or process, sync or restore).
- `SQLiteConfiguration.rejectsDoubleQuotedStrings` (default `false`): turns off
  double-quoted string literals (`SQLITE_DBCONFIG_DQS_DML` and `_DDL`) on the
  writer and every reader, read back at open (`settingMismatch` otherwise). A
  misspelled `"column"` then fails instead of becoming a string. Linux's vendored
  engine is already compiled with `SQLITE_DQS=0`; Apple's system SQLite accepts
  double-quoted strings unless the option is on.
- `SQLiteEffectiveSettings.doubleQuotedStringLiterals`: whether the writer accepts
  them.
- `IsolatedEngine` package trait (off by default, no dependency): links the
  vendored SQLite on every platform with its 271 external symbols renamed to
  `sqliteswift_sqlite3_*`, so the process can also load another SQLite without
  either copy interposing the other. Apple platforms then run the same engine and
  compile options as Linux. The headers are generated by
  `Scripts/generate-isolated-prefix.sh`; `Scripts/check-isolated-engine.sh` checks
  the symbol inventory. See Documentation/IsolatedEngine.md.
- `SQLiteSwiftVector` product and `SQLiteVector` trait (off by default, no
  dependency, enables `IsolatedEngine`): exact vector search with SQLite-Vector
  1.2.0, vendored unmodified and compiled with every symbol prefixed.
  `SQLiteConfiguration.vectorColumns` declares the columns to prepare on each
  connection, and `SQLiteEmbedding` validates embeddings and stores them as
  FLOAT32 BLOBs. The core gains only a package-level per-connection hook. Adds the
  Apache-2.0 notice for SQLite-Vector and the MIT notice for its FP16 headers. See
  Documentation/VectorSearch.md.

### Changed

- The vendored SQLite (Linux, and every platform under `IsolatedEngine`) is now 3.55.0
  (was 3.54.1) (#57). Compile options and the Swift API are unchanged. SQLite's own
  changes can show up in SQL: JSON5 input accepts keywords such as `Infinity` as
  unquoted labels, FTS5 refuses `secure-delete` on a contentless-delete table, and
  `ALTER TABLE ... RENAME COLUMN` refuses a rename it can't carry into a `USING` or
  `NATURAL JOIN`. See the [release notes](https://sqlite.org/changes.html). Apple's
  system SQLite is unaffected.
- The `SwiftJSON` trait accepts Swift-JSON 2.x next to 1.x (`1.10.0..<3.0.0`, was
  `1.10.0..<2.0.0`) (#89). A package that pins Swift-JSON 2.0.0 could not resolve with
  the trait on. No API change, and the graph without the trait stays empty. A package
  that uses the trait without declaring Swift-JSON itself moves to 2.x on its next
  `swift package update`; declare `from: "1.14.1"` to stay on 1.x.
- `.json(T.self)` with Swift-JSON 2.x also reads `Decimal` and `URL` values that 1.x
  stored as objects, so existing rows stay readable. Reading doesn't rewrite a row; the
  next save stores the 2.x form, which 1.x can't read. Migration notes:
  Documentation/JSONRepresentations.md.

### Fixed

- `SQLiteTemporaryDirectory` read the name `mkdtemp` returned after the template
  buffer's lifetime had ended. Optimized builds could reuse that memory and crash
  with "initialize overlapping range" (seen on the Swift 6.2.3 Linux job). The name
  is now read inside the buffer's scope.

### Tests

- Integrated profile (#69, #72): `Experiments/IntegratedConsumer/KVAdapterGraph` runs
  Swift-KV's SQLite adapter against the fixture and replaces the held scenario.
  No library change.
- Integrated profile (#72): the observed-projections scenario now runs instead of
  being held. It follows an aggregate through `SQLiteModelStore.projection(reading:)`
  and `requestResync()`. Both consumer graphs are pinned to main `80110a7`.
- Swift-JSON 1.x and 2.x (#89): `JSONCompatibilityTests` checks rows stored by 1.x,
  integers beyond 2^53, long decimals, look-alike names, empty and null values,
  malformed input, limits, the canonical contract, rollback, reopen and original bytes
  in a BLOB. `Experiments/SwiftJSONCompatibility` resolves and tests four outside
  graphs with and without the trait; CI runs it on Linux and macOS.
- Recovery and changesets (#71): `Experiments/SessionChangesets` builds the vendored
  amalgamation a second time with the session extension and tests capture and apply
  (composite keys, `WITHOUT ROWID`, JSONB, incremental BLOB writes, chunk
  replacement, omissions, replay, gaps, foreign keys, schema drift, rollback,
  streaming, an oracle). `Experiments/Replication` runs a single writer next to
  Litestream with a temporary file replica (seed, `kill -9`, deletes, point-in-time
  restore, reseed). Neither changes the shipping engine or graph.
  `Documentation/RecoveryAndChangesets.md` has the decisions for replication,
  historical recovery and logical changesets.
- Integrated profile (#72): `Experiments/IntegratedConsumer` is an outside SwiftPM
  consumer pinned to a Swift-SQLite revision. It runs records, JSONB documents and a
  scoped key-value mapping as one revision with rollback and reopen, joins, windows,
  an indexed document filter, typed projections, live record queries, FTS5, vector
  and hybrid search with stale-embedding exclusion (trait `Vector`), payload ranges,
  reconstruction from a backup, and immutable, image and live read-only sources. The
  default graph doubles as the negative consumer; a separate graph runs Swift-SQL's
  SQLite adapter against the same fixture. Documentation/IntegratedProfile.md
  has the capability matrix and an adoption proposal. No library change.
- Chunked assets (#70): `ChunkedAssetTests` stages immutable chunk rows of an
  object of unknown size over the row limit. It verifies length and SHA-256 in
  one snapshot and publishes atomically. It covers random ranges, readers
  during staging, resume after restart, verification failures, abandoned staging,
  a cancelled writer and a full disk. `Experiments/AssetIO` measures up to 1 GiB.
- Key-value persistence witness (#69): `KeyValueFixtureTests` uses a disposable
  STRICT, WITHOUT ROWID table (map identity, BLOB key, non-null TEXT payload) on
  raw transactions. It covers exact bytes (NFC versus NFD, embedded NUL, empty
  key and payload), byte ordering, isolated maps, absence versus JSON `null`
  versus SQL NULL, insert-only, update-only, in-place UPSERT, remove with the
  prior value, batch rollback, reopen, a migration, size and read limits, and an
  uncertain commit that is never retried. Test-only;
  `Documentation/KeyValuePersistence.md` has the matrix and the consumer's
  checks.
- Documents in the relational model (#65): `DocumentCorpus` (authors, versioned
  JSONB documents, derived tags and generated columns, each with a declared
  authority) and `DocumentWorkloadTests` (CRUD, version-checked replace, partial
  path updates, joins, array traversal, index use, deletes with RESTRICT and
  CASCADE, absence versus JSON null, strict admission versus JSON5, byte-wise
  member names, number precision, a failed multi-record write after reopen, a
  migration). Test-only; `Documentation/DocumentWorkload.md` has the matrix.
- Capability baseline (#63): `ProfileBaselineTests` probes the engine behind
  SQLiteSwift with real SQL on a temporary database (STRICT tables, foreign keys,
  disabled double-quoted string literals, bindings, ordering, joins, CTEs, window
  functions, JSON text, JSONB, FTS5, result limits, operation budgets, blocked
  extension loading) and checks that the runtime engine is the vendored
  amalgamation on Linux. It reports each capability as pass, unsupported, denied
  or fail, and fails explicitly when a requested profile is not satisfied (vector
  search is the negative control). `SQLITE_PROFILE_REPORT=<file>` writes a
  versioned JSON report without paths. Test-only: no public API change.
- Read-only projections (#67): `ReadProjectionTests` maps an aliased join, a
  grouped aggregate, a window over dates, computed scalars, JSON (SQL NULL versus
  JSON null versus a missing member) and an FTS5 rank by position with the existing
  API. It covers zero rows, ties, duplicate and missing aliases, exact raw values,
  integer precision, row and byte limits, cancellation, one snapshot per read and
  the read-only reader. `Experiments/SQLProjections` runs Swift-SQL output through
  `queryRaw` and compares it with hand-written SQL. Documentation/ReadProjections.md
  records the mapping. With the `SQLiteVector` trait, `VectorProjectionTests` maps
  a vector rank and a hybrid FTS5 plus vector ranking (reciprocal rank fusion)
  and checks both against a Swift reference. Test-only: no API change.
- JSON representations (#65, trait `SwiftJSON`): `JSONRepresentationTests` checks
  the boundaries between SQLite JSON text, JSONB, `.jsonText` and `.canonicalJSON`.
  It covers the typed refusal of JSONB by `.jsonText`, `json()` as the explicit
  conversion, exact number spellings through JSONB versus narrower SQL scalars,
  canonical bytes read as text and not as JSONB, duplicate names and JSON5
  accepted by SQLite but refused by the codec, and NFC and NFD names kept
  distinct. `Documentation/JSONRepresentations.md` has the matrix. Test-only.

### Documentation

- AGENTS.md and CONTRIBUTING.md name both opt-in bridge products that may carry
  external packages: `SQLiteSwiftServer` and `SQLiteSwiftJSON` (trait `SwiftJSON`).
  The default dependency graph stays empty.

### Toolchain

- CI: the Xcode-toolchain macOS job (`macOS / build, test, iOS cross-compile, docs`)
  moves from the maintainer's self-hosted Mac to GitHub-hosted `macos-26`, now that
  the repository is public. Its name, steps and schedule stay the same, so pull
  requests from forks run it too.
- CI: that job now builds with swift.org's Swift 6.4.2 and the newest Xcode SDKs on
  the image. The image's default Xcode 26.6 (Swift 6.3.3) crashes the compiler
  while building the test target; the library itself builds.

## 1.7.0 — 2026-12-19

### Toolchain

- Swift 6.2 is the new floor (`swift-tools-version: 6.2`, was 6.4). No source
  change: the full suite (254 tests) passes on Swift 6.2.0, 6.2.3 and 6.4, debug and
  release. CI gains a Linux job on 6.2.0 and 6.2.3. Trait floors: `Metrics` and
  `Tracing` from 6.2.0; `Logging` and `ServiceLifecycle` from 6.2.3 (swift-log 1.17
  and later use `@nonexhaustive`, which 6.2.0 rejects); `SwiftJSON` from 6.2.3 with
  Swift-JSON 1.14.1 or later (older ones declare 6.4). With every trait off, SwiftPM
  fetches no dependency.
- Swift 6.2.x debug builds can crash the compiler (IRGen, signal 11) on
  `catch SQLiteError.Code.x { ... }` when the `catch` body contains `try await`.
  The Getting Started guide, its test, the README and the developer kit now show
  `catch where error.code == .x`, which works on every supported toolchain.

### Developer kit

- Developer kit 0.8.0: pinned to library 1.6.0 (tag, commit and tree in
  `compatibility.json`); an image-source recipe (seal a database, take its bytes,
  read them through `SQLiteImage` and a confined source without touching a file,
  and the `tooBig` and `corrupt` refusals); `versions.md` lists 1.5.1 and 1.6.0.

## 1.6.0 — 2026-12-14

The image profile, for Content Collections 1.2 (SQLite files as a content format,
read from bytes it has already bounded and hashed). Purely additive: existing code,
configurations and databases behave as in 1.5.1.

### Added

- `SQLiteImage`: the bytes of a complete database in memory. `init(bytes:maxBytes:)`
  and `init(copying:maxBytes:)` refuse an image larger than `maxBytes` (default
  256 MiB, `.tooBig`) before copying, then check the 100-byte header before SQLite
  sees it: magic string and page size (`.corrupt`, result code `notADatabase`), a
  whole number of pages and at least the size the header records (`.corrupt`), and
  rollback mode; a WAL database is refused with `.settingMismatch`
  (`journal_mode`), as for immutable files. Equal when the bytes are equal.
- `SQLiteSourceMode.image` and `SQLiteSourceConfiguration(image:)` (with the new
  `image` property): an `SQLiteSource` on an image. SQLite opens the buffer with
  `sqlite3_deserialize` and `SQLITE_DESERIALIZE_READONLY` on a private connection
  and never writes, resizes or frees it; the image owns the buffer and every source
  keeps it alive until its connection is closed, so several sources share one image
  without another copy. The source touches no file. Confinement, `query_only`,
  `DEFENSIVE`, finite limits, `fileIdentity`, `integrityCheck()` and `quickCheck()`
  work as for file sources; below them, a write fails in SQLite's in-memory file
  layer with `readOnly` (tested).
- The DocC article "Reading a database you didn't create" has a section on images.

### CI

- Platform-independent work runs on Linux only, following the portfolio's CI rule:
  the Linux workflow gains the API-breakage check and the documentation build. The
  macOS workflow keeps what needs Apple platforms (build and tests against the
  system SQLite, Thread Sanitizer there, iOS device and simulator builds) and runs
  on the GitHub-hosted runner; the self-hosted Mac runs only on `main`, weekly and
  on demand.

## 1.5.1 — 2026-11-30

Documentation and tests, from a full audit of 1.5.0. Nothing in the public API or
its behavior changes; upgrading from 1.5.0 needs no code change. Every public
declaration is now documented and the docs build enforces it, `SQLiteSwiftTesting`
has its own DocC catalog, the README and the catalog show diagrams of the
architecture, commit outcomes and sealing, and the tests wait on observable state
instead of fixed sleeps, with time limits, tags and coverage of the remaining API.
The developer kit moves to 0.7.0 with a recipe for sealed sources.

### Documentation

- Every public declaration now has a doc comment (160 were missing, among them
  the `SQLiteResultCode` constants, the `SQLiteError` factories, the limits'
  initializers and the observer kinds). The main entry points (`open`, `write`,
  `read`, `compareAndSet`, the query methods, `SQLiteSource`, backups and checks)
  list what they return and which error codes they throw.
- `Scripts/check-doc-comments.py`, run by `Scripts/build-docs.sh`, fails on a public
  declaration without a doc comment.
- `SQLiteSwiftTesting` has its own DocC catalog: an overview and the article
  "Testing your store" (the 13 conformance checks, fault injection, temporary
  directories, the manual clock, latches instead of sleeps, crash images). It is
  built with the other archives.
- Diagrams: the README shows how connections and threads fit together, how a write
  ends (committed, not committed, or unknown until resolved), the sealing chain and
  the products with their traits, as Mermaid. The DocC catalog shows the first three
  as SVG in light and dark variants, generated by `Scripts/render-diagrams.py`.

### Tests

- Tests wait on observable state instead of fixed sleeps: the connection pool
  exposes how many callers wait and whether it is closing, and a bounded
  `eventually` helper waits for that. Sleeps remain only where a duration is what
  the test measures or simulates.
- Every suite of the core tests has a two-minute time limit, so a deadlock fails one
  test instead of hanging the run, and tags (`concurrency`, `durability`, `limits`,
  `source`, `conformance`, `documentation`) to run related suites together.
- New tests for API that no test reached: the `SQLiteValue` initializers and
  `byteCount`, optional row accessors, raw-row indexing, timestamp ordering, every
  error description and accessor, the source's path and busy-timeout checks, a
  rolled-back write and the global tracer in tracing, a conformance check that
  fails on a hostile setup, and the examples of "Testing your store".

### Changed

- Developer kit 0.7.0: pinned to library 1.5.0; a sealed-source recipe (seal a
  rollback store with `vacuum(into:)`, read it as a confined immutable
  `SQLiteSource`), a "Reading a file you don't own" section and the 1.5.0 row in
  the skill, and a sealed-artifact evaluation case.

## 1.5.0 — 2026-11-29

Confined read-only acquisition and a rollback-store profile, requested and qualified
by Content Collections: its Blog fixture, acquired through an immutable
`SQLiteSource` from a sealed rollback store, rendered the exact 781-byte HTML on
macOS ARM64 and Linux ARM64 (candidate `c6137b9`). Everything is additive:
`Scripts/check-api.sh` against 1.4.0 reports no breaking change, and the core keeps
zero dependencies. Two behaviors change for the better: `vacuum(into:)` and
`backup(to:)` sync their copy before returning, and the statement cache now keys SQL
by its bytes. Upgrading from 1.4.0 needs no code change.

### Added

- `SQLiteSource`: a database opened read-only on its own, with no writer, no
  migrations, no file creation and no journal-mode change. Several queries in one
  `read` see the same snapshot. Two explicit modes: `.immutable` (a rollback-mode
  file that doesn't change: no locks, no sidecar files; a WAL file is refused) and
  `.live` (a database another connection may still write). Reads need a finite
  timeout and instruction budget; an optional `SQLiteFileIdentity` is checked, never
  written. Requested by Content Collections for confined acquisition.
- `SQLiteConfinement`: a default-deny policy. The connection is opened with
  `READONLY | NOFOLLOW | PRIVATECACHE` and configured with `DEFENSIVE`,
  `trusted_schema=OFF`, `query_only=ON`, `temp_store=MEMORY`, `mmap_size=0`, no
  attached databases and finite `sqlite3_limit` values, each read back. An
  authorizer permits only `SELECT`, reads of the declared tables and calls of the
  declared functions (a JSON-capable default set), also when SQLite prepares a
  statement again after a schema change.
- Error code `notAuthorized`, naming the refused action in `reason`.
- Rollback-store profile: `SQLiteConfiguration.rollbackStore(path:)` (one
  connection, `journal_mode=DELETE`, `synchronous=EXTRA`, `F_FULLFSYNC` on Apple
  platforms, each read back, never a fallback to WAL), for a private single-writer
  staging database. `SQLiteConfiguration.journalMode` (`SQLiteJournalMode.wal`, the
  default, or `.delete`, which requires `readerCount == 0`). An existing WAL file is
  switched to rollback mode. Its `vacuum(into:)` copy opens as an immutable
  `SQLiteSource`.
- `SQLiteSource.integrityCheck(maxProblems:limits:)` and `quickCheck(maxProblems:limits:)`:
  check a sealed file without opening it read-write; the caller's SQL still can't
  run pragmas.

### Fixed

- The statement cache keys statements by the exact UTF-8 bytes of their SQL.
  Before, two SQL texts that Swift's `String` treats as equal (canonically
  equivalent Unicode, such as a precomposed `é` and `e` + combining accent) shared
  one cached statement, so the second ran the first's SQL. Affects every
  connection with a statement cache since 1.0.
- Confinement, before release: a declared function no longer grants reading a
  table of the same name (a table named `length`, or one that shadows `json_each`);
  only a declared table-valued function is read like a table, and only while no
  table or view of the schema has its name. Table and function names compare by
  their UTF-8 bytes with ASCII case folded, as SQLite compares identifiers, not by
  `String` equality.
- `SQLiteSource` admits only regular files: a directory, FIFO, socket or device is
  refused with `cantOpen` before SQLite opens it. The file is opened without
  blocking and checked on its descriptor (a FIFO without a writer no longer blocks
  the open), and the open fails if the path names another file once SQLite has
  opened it.
- Internal pragmas and the schema check stay permitted when SQLite prepares them
  again during a step after a schema change, so `integrityCheck` on a live source
  no longer fails with a spurious `notAuthorized`.

### Changed (durability)

- `vacuum(into:)` and `backup(to:)` now return only after the copy and its directory
  entry reached stable storage (`fsync`, and `F_FULLFSYNC` on Apple platforms with
  `appleFullFSync`). SQLite itself doesn't sync the file `VACUUM INTO` writes. A
  failed sync throws `ioError` and removes the copy. `vacuum(into:)` documents that
  its copy is in rollback mode, so it opens as an immutable `SQLiteSource`.
  The durability is the file system's for those calls: `fsync` where
  `F_FULLFSYNC` isn't supported, and a directory sync refused as unsupported
  (`EINVAL`) is skipped. The destination check isn't an atomic exclusive create;
  write copies into a private staging directory.

### Changed

- Developer kit 0.6.0: pinned to library 1.4.0; a canonical JSON recipe
  (`.canonicalJSON`, the consumer enables the `SwiftJSON` trait), the codec in the
  skill's JSON section and version table, and a canonical-hash evaluation case.

## 1.4.0 — 2026-11-29

Canonical JSON. Everything is additive: `Scripts/check-api.sh` against 1.3.0
reports no breaking change and defaults are unchanged. Without the `SwiftJSON`
trait nothing changes and the dependency graph stays empty; with it, Swift-JSON
1.10.0 or later is required. Upgrading from 1.3.0 needs no code change.

### Added

- `SQLiteCodec<JSON>.canonicalJSON` (trait `SwiftJSON`): RFC 8785 canonical bytes
  as a BLOB, so equal JSON values give equal bytes for hashes, signatures, content
  addresses and deduplication. Writing refuses numbers that canonical JSON can't
  spell exactly; reading refuses bytes that aren't canonical. The `SwiftJSON` trait
  now requires Swift-JSON 1.10.0, which ships `JSONCanonicalWriter`.

### Changed

- Developer kit 0.5.0: pinned to library 1.3.0; two JSON recipes (JSON in SQL,
  typed JSON predicates), a JSON section and the `SQLiteSwiftJSON` product in the
  skill, and a JSON evaluation case.

## 1.3.0 — 2026-11-28

JSON. Everything is additive: `Scripts/check-api.sh` against 1.2.0 reports no
breaking change, defaults are unchanged, and the Swift-JSON codecs live behind the
opt-in `SwiftJSON` trait, so without it the dependency graph stays empty. Upgrading
from 1.2.0 needs no code change.

### Added

- Typed JSON predicates: `SQLitePredicate` gains `equals`, `notEquals`, `lessThan`,
  `lessThanOrEqual`, `greaterThan`, `greaterThanOrEqual`, `isIn`, `notIn`, `isNull`,
  `isNotNull` with a `path:` (`SQLiteJSONPath`) and `contains(_:path:_:)` for arrays.
  The path is checked (`$`, `.name`, `[index]` only) and written as a literal, so an
  index on the same path is used; values are bound. They work wherever predicates
  are accepted, the model layer included.
- Swift-JSON codecs (`SQLiteSwiftJSON`, trait `SwiftJSON`; without the trait the
  graph stays empty): `SQLiteCodec<JSON>.jsonText` stores an exact Swift-JSON value
  as compact JSON text (numbers as parsed) that SQLite's JSON functions and path
  indexes work on; `SQLiteCodec.json(_:)` does the same for any `Codable` type through
  Swift-JSON's exact coding. Reading refuses invalid JSON, JSONB BLOBs and NULL,
  naming the column. An RFC 8785 canonical codec follows once Swift-JSON releases
  its canonical writer (it is not in 1.9.0).

### Documentation

- JSON in SQL: a Getting Started section and tests on every platform (JSONB
  storage, path filters, `json_each`, an index on a path that the planner uses,
  exact integers above 2^53, malformed input refused, `jsonb_set`).

### Changed

- Developer kit 0.4.0: pinned to library 1.2.0; three new recipes (live results,
  resuming after a restart, records from custom SQL), server guidance for the model
  layer in the skill, and an SSE-with-resume evaluation case.

## 1.2.0 — 2026-11-23

The model layer on the server. Everything is additive: `Scripts/check-api.sh`
against 1.1.0 reports no breaking change and defaults are unchanged. Upgrading
from 1.1.0 needs no code change; the change log is opt-in and has its own
migration.

### Added

- Records from your own SQL: `SQLiteTransaction.fetchAll(_:sql:_:limits:)` maps a
  query's columns to a record by name, for joins, projections and custom ordering.
  Missing or ambiguous columns are errors that name the column; extra columns are
  ignored; results are never truncated.
- `Observations` (SE-0475) works with `SQLiteModel` handles and `SQLiteLiveQuery`:
  tested and documented for consumers outside SwiftUI.
- Async live results without the main actor: `SQLiteModelStore.records(_:where:limits:bufferSize:)`
  returns `SQLiteLiveRecords`, an `AsyncSequence` of the current filtered result:
  first the result, then one new result per change. Bursts are coalesced into one
  read, unchanged results are skipped, a full buffer leads to a fresh read, and the
  sequence ends on cancellation or when the store closes.
- Resumable change stream: `SQLiteModelStore(database:changeLog:)` with
  `ChangeLog.retain(batches:)` (default 10,000) writes every committed batch to a
  bounded log in the same transaction (`SQLiteModelSchema.changeLogMigration(version:)`
  creates it), and `subscribe(after:bufferSize:limits:)` continues after the last
  processed sequence, also after a restart: the missed batches first, then the live
  ones, exactly once. It delivers `resyncRequired` instead when the log was pruned
  past the point, the store is behind, or the missed batches don't fit the buffer.

### Changed

- Developer kit 0.3.0: pinned to library 1.1.0; four new recipes (backup and
  maintenance, observer, fault injection, migration checksums), a "Operating on a
  server" section and the `SQLiteSwiftServer` product in the skill, two new
  evaluation cases.

## 1.1.0 — 2026-11-16

Operate it on a server. Everything is additive: `Scripts/check-api.sh` against 1.0.0
reports no breaking change, defaults are unchanged, and without a package trait the
dependency graph is still empty. Upgrading from 1.0.0 needs no code change.

### Added

- Backups and maintenance: `backup(to:pagesPerStep:limits:progress:)` copies the
  database from one read snapshot with `sqlite3_backup`, in steps that honor
  deadlines and cancellation; `vacuum(into:limits:)` writes a compacted snapshot
  without occupying the writer; `integrityCheck(maxProblems:limits:)` and
  `quickCheck(maxProblems:limits:)` return a typed `SQLiteIntegrityReport`;
  `optimize(limits:)` and `incrementalVacuum(pages:limits:)`. Destinations are never
  overwritten, and a stopped or failed copy leaves no file.
- Observation hooks: `SQLiteConfiguration.observer` takes an `SQLiteObserver`
  that sees every operation (`SQLiteOperation.Kind`: read, write, resolve_commit,
  checkpoint, backup, vacuum_into, integrity and quick checks, optimize,
  incremental vacuum) with the wait for a connection, the duration and the outcome
  (succeeded, rolled back, failed). Both callbacks run on the calling task, so
  task-local context (tracing, logging) is available. No observer, no cost.
- Fault injection for consumers: `SQLiteSwiftTesting` adds
  `SQLiteDatabase.injectFault(_:)` with `SQLiteFault.commitOutcomeUnknown`, so a
  store can test its handling of an unknown commit with a real failing `COMMIT`.
- Server bridges (`SQLiteSwiftServer`), each behind an opt-in package trait so the
  default dependency graph stays empty: `SQLiteMetricsObserver` (trait `Metrics`,
  swift-metrics: operation duration, connection wait, error counts with bounded
  dimensions), `SQLiteTracingObserver` (trait `Tracing`, swift-distributed-tracing:
  a client span per operation, nested under the caller's span, errors recorded),
  `SQLiteLoggingObserver` (trait `Logging`, swift-log, `Logger.current` by default),
  `SQLiteDatabaseService` (trait `ServiceLifecycle`: closes the database on graceful
  shutdown, optional scheduled checkpoint and optimize). `SQLiteObservers` combines
  several observers.
- Migration checksums (opt-in): `SQLiteConfiguration.verifiesMigrationChecksums`
  records each applied migration's `checksum` (FNV-1a 64 of version, name and SQL)
  in `sqliteswift_migration_checksums` and refuses a file whose applied migrations
  changed (`SQLiteError.Code.migrationModified`) before any new migration runs.
  Existing files are adopted, not refused.
- SQLite release watch: `Scripts/check-sqlite-release.sh` and a weekly workflow that
  opens an issue (once per release) when sqlite.org publishes a newer amalgamation.
- FTS5 full-text search on Linux (the vendored engine is compiled with
  `SQLITE_ENABLE_FTS5`), matching Apple's system SQLite.

### Changed

- Developer kit 0.2.0: pinned to library 1.0.0 (tag, commit and tree in its
  compatibility map); new integrations use `from: "1.0.0"`; the version reference
  lists 1.0.0. All 13 recipes pass against the published 1.0.0 tag.

## 1.0.0 — 2026-11-15

The first stable release. The public API is the one frozen in 0.9.0, unchanged:
from now on, only a major release may break source compatibility. 0.9.0 was
validated downstream by Swift-MCP-Server-Core (build, its task-store tests and the
conformance kit, also under ThreadSanitizer) with nothing changed but its version
pin.

Upgrading from 0.9.0: change the requirement to `from: "1.0.0"`; no code changes.

### Documentation

- ROADMAP: the plan after 1.0.0 — 1.1.0 operates it on a server, 1.2.0 brings
  the model layer to servers, profiles follow by demand; a modern-Swift watch list
  and clearer non-goals.

### Added

- A dependency-free benchmark package (`Benchmarks/`, `Scripts/run-benchmarks.sh`)
  and a recorded baseline for 1.0.0 (`Documentation/Benchmarks.md`).
- CI: the GitHub-hosted macOS job also runs the tests with the Swift 6.2 upcoming
  feature `NonisolatedNonsendingByDefault` (SE-0461); all tests pass with it.
- Developer kit 0.1.0 for coding agents, pinned to library 0.9.0: an
  instruction-only `swift-sqlite` skill (Claude Code plugin marketplace and the
  portable Agent Plugins format) with references and 13 recipes compiled and run
  from one consumer package. `Scripts/validate_developer_kit.py`,
  `Scripts/run_kit_recipes.sh` and `Scripts/package_developer_kit.py`; CI validates
  the kit and runs every recipe against each pull request. The library is unchanged.
- `AGENTS.md` for contributors.
- `NOTICE` file (Apache-2.0); SPDX headers on every source, script and workflow
  file.

### Changed

- README: release, Swift and platform badges, an overview of the four products and
  the developer kit, when the package fits and when not, and the protected `main`.
- CONTRIBUTING, SECURITY, the bug report form (a product field) and the pull
  request template cover the model layer and the developer kit.
- The observable-context research spike is marked as historical and points to the
  shipped model layer.

## 0.9.0 — 2026-11-15

Release candidate for 1.0.0: the API is frozen, and the repository is ready for
public use.

### Breaking changes

- `SQLitePredicate` is a struct instead of an enum, so operators can be added in 1.x.
  Predicates are built with the same spellings (`.equals`, `.notIn`, `.and`, …);
  only code that pattern-matched on predicate cases changes.
- `SQLiteError.isStop` is renamed `isInterruption`.

### Added

- Opt-in model layer, two new products (design and evidence:
  `Documentation/MODEL-ARCHITECTURE.md`):
  - `SQLiteSwiftModels`: `SQLiteRecord` with `SQLiteRecordDescriptor` and typed
    `SQLiteColumn`s; strict `SQLiteCodec`s (text, BLOB, integer, Int, Bool, REAL,
    decimal text, UUID as text or BLOB, timestamp, Unix milliseconds, optional,
    raw-value enums); `SQLiteRecordSnapshot` with `SQLiteRecordVersion` (revision
    plus a random incarnation, so a reused key never matches an old version);
    `fetch`, `fetchAll` and `verifySchema`; conditional `insert`, `update`,
    `save(_:expecting:)` and `delete` returning `SQLiteRecordWriteOutcome`
    (`inserted`, `updated`, `deleted`, `conflict(current:)`, `missing`);
    all-or-nothing batches (`SQLiteDatabase.writeRecords(_:)`); `SQLiteModelStore`
    with a committed-change stream (snapshot handoff without gaps, bounded buffers
    ending in `resyncRequired`); `SQLiteModelSchema` for the store's tables.
  - `SQLiteSwiftModelContext`: main-actor `SQLiteModelContext` with one
    `@Observable` `SQLiteModel` handle per record (`clean`, `dirty`, `saving`,
    `conflicted`, `deleted`, `indeterminate`), atomic conditional `save()`, explicit
    `useRemote`, `keepLocal` and `discard`, `resolveIndeterminate()` for unknown
    commit outcomes, `observeChanges()` for live handles, and `SQLiteLiveQuery`.
  - DocC catalogs and guides for both; `Scripts/build-docs.sh` builds every module.
- `SQLiteError.Code.schemaMismatch` and `.invalidStoredValue` (with
  `SQLiteError.column`), used by the model layer.
- `SQLiteSynchronous.extra` (`PRAGMA synchronous=EXTRA`).
- Community files: SECURITY.md (private vulnerability reporting), CONTRIBUTING.md,
  CODE_OF_CONDUCT.md, issue forms, a pull request template, CODEOWNERS.
- CI: Thread Sanitizer on macOS and Linux, Address Sanitizer on Linux, an API-breakage
  check against the latest release (`Scripts/check-api.sh`), a GitHub-hosted macOS
  job so pull requests from forks get macOS coverage, and Dependabot for GitHub
  Actions.
- `.spi.yml` for the Swift Package Index (documentation for every product).
- README for public use, with the versioning policy.

### Fixed

- SQLite is initialized once (`sqlite3_initialize()`) before connections open on
  several threads at the same time; SQLite's implicit initialization inside
  `sqlite3_open_v2` raced (found by ThreadSanitizer on Linux).
- Internal locks use `pthread_mutex_t`, which ThreadSanitizer sees on every platform,
  instead of `Synchronization.Mutex`, whose Linux futex lock it cannot see.
- Tests: the concurrency gauge uses `SQLiteLocked` instead of `Mutex`, which
  ThreadSanitizer on Linux reported as a race under contention.
- CI: Linux ThreadSanitizer runs with ASLR disabled; the one remaining known-benign
  SQLite report and the XCTest runner's exit-time leaks are suppressed with reasons.

### Changed

- Enums that will never gain cases say so in their documentation.
- The 0.1.0 acceptance record moved to `Documentation/Acceptance-0.1.0.md`.

## 0.2.0 — 2026-11-12

Truthful and bounded. This release changes the error and conformance-kit APIs so
that later releases can add error codes and checks without breaking callers; see
"Migrating from 0.1.0".

### Breaking changes

- `SQLiteError` is a struct instead of an enum. Match on `error.code`
  (`SQLiteError.Code`, a struct with static members) with a `default` branch, or
  catch by code: `catch SQLiteError.Code.busy { … }`. Detail moved to typed
  accessors: `details`, `underlying`, `reason`, `limit`, `databaseVersion` and
  `supportedVersion`, `migrationVersion` and `migrationName`, `typeMismatch`,
  `setting`. Static factories keep the old construction spellings
  (`.invalidArgument("…")`, `.schemaTooNew(databaseVersion:supportedVersion:)`).
- `SQLiteConformanceKit.Check` is a struct instead of an enum. `allCases` and the
  static names are unchanged; `rawValue` is now `name`; a `switch` needs a `default`.

### Added

- Operation limits: `SQLiteOperationLimits(timeout:maxInstructions:)` per call
  (`read(limits:)`, `write(limits:)`, `writeOrRollback(limits:)`) or for the whole
  database (`SQLiteConfiguration.operationLimits`). Deadlines also bound the wait
  for a connection and for locks. New codes `.deadlineExceeded` and
  `.instructionLimitExceeded`; the first cause (cancellation, deadline, budget) is
  reported, and a stop never reaches the next operation on the connection.
- Commit outcomes: `SQLiteCommitOutcome` (`.committed`, `.notCommitted`, `.unknown`)
  from `writeReportingOutcome(limits:_:)`, and `resolveCommit(limits:_:)`, which
  decides an unknown outcome on a fresh read-only connection.
- Raw rows: `SQLiteRawValue` and `SQLiteRawRow` keep TEXT as its exact stored bytes
  (invalid UTF-8 and embedded NUL included); `queryRaw(_:_:limits:)` and
  `executeRaw(_:_:)`.
- File identity: `SQLiteFileIdentity` (`application_id`, optional `page_size` and
  `auto_vacuum`) is written to new files and checked on existing ones; a mismatch
  throws `.fileIdentityMismatch` without writing. `adoptsUnmarkedFiles` marks files
  created before an identity was adopted. `SQLiteAutoVacuum`.
- `effectiveSettings()` also reports `applicationID`, `pageSize`, `autoVacuum`,
  `mmapSize`, `maxLength` (`SQLITE_LIMIT_LENGTH`) and `compileOptions`.
- Conformance kit: checks `commitOutcome`, `operationLimits`, `settingsVerification`
  and `fileIdentity` (13 checks).

### Fixed

- Column reads call `sqlite3_column_text`/`sqlite3_column_blob` before
  `sqlite3_column_bytes`, as SQLite documents.
- `Scripts/build-docs.sh` finds `docc` in the active Xcode toolchain when it isn't on
  `PATH`.
- CI: the macOS job on the self-hosted runner no longer runs for pull requests from
  forks, now that the repository is public. Linux CI still runs for them.

### Migrating from 0.1.0

| 0.1.0 | 0.2.0 |
| --- | --- |
| `catch SQLiteError.busy(let d)` | `catch let e as SQLiteError where e.code == .busy` (detail: `e.details`) |
| `catch SQLiteError.commitOutcomeUnknown(_)` | `catch SQLiteError.Code.commitOutcomeUnknown` |
| `guard case .constraint(let d) = error` | `guard error.code == .constraint, let d = error.details` |
| `case .schemaTooNew(let found, let supported)` | `error.databaseVersion`, `error.supportedVersion` |
| `case .migrationFailed(let v, let name, let underlying)` | `error.migrationVersion`, `error.migrationName`, `error.underlying` |
| `case .settingMismatch(let s, let e, let a)` | `error.setting?.name`, `.expected`, `.actual` |
| `switch error { case .busy: … }` | `switch error.code { case .busy: … default: … }` |
| `SQLiteConformanceKit.Check.x.rawValue` | `.name` |

## 0.1.0 — 2026-11-12

- Module names: `SQLiteSwift` (library), `SQLiteSwiftTesting` (test kit), `CSQLiteSwift`
  (Linux C target). Not `SwiftSQLite`, which clashes with a private Apple framework.
- `SQLiteSwift`: `SQLiteDatabase` with one `BEGIN IMMEDIATE` writer and a bounded
  reader pool on WAL snapshot transactions, or a single connection. Each connection
  has a dedicated thread, joined on `close()`.
- `synchronous=FULL` by default, `NORMAL` as opt-in; writes return after `COMMIT`.
  On Apple platforms `fullfsync` and `checkpoint_fullfsync` are on by default
  (`appleFullFSync`). Every applied setting is read back at open
  (`SQLiteError.settingMismatch`); `effectiveSettings()` reports them.
- Truthful commit errors: `SQLiteError.commitOutcomeUnknown` when `COMMIT` failed after
  the transaction ended; every other thrown error means "not committed".
- Typed `.cantOpen` and `.ioError` (extended code); a non-writable database file fails
  at open with `.readOnly`.
- Guarded compare-and-set (`alsoRequire:` with typed, bound `SQLitePredicate`) and
  `.guardFailed(currentVersion:)`; keyset pagination with `queryPage`.
- Bounded busy handler (default 5 s) → `SQLiteError.busy`; task cancellation →
  `sqlite3_interrupt` → `SQLiteError.interrupted`.
- Forward-only `user_version` migrations, one transaction each; newer databases are
  refused untouched with `.schemaTooNew`.
- Compare-and-set helper with typed `.updated` / `.conflict` / `.notFound` results;
  `writeOrRollback` for rolling back with a value.
- Bounded reads: per-query row limits and byte budgets (1 MiB default, 16 MiB hard cap,
  also `SQLITE_LIMIT_LENGTH`), `readBlob` with a `length(col)` pre-check, bounded LRU
  prepared-statement cache.
- Injectable `SQLiteClock`; expiry helpers `deleteExpired`, `countExpired`, `deadline`.
- WAL checkpoints (passive, full, restart, truncate).
- Optional iOS data-protection class.
- `SQLiteSwiftTesting`: `SQLiteConformanceKit` (9 checks), `SQLiteManualClock`,
  `SQLiteTemporaryDirectory`, `SQLiteTestLatch`, `SQLiteCrashImage`.
- Linux: pinned, unmodified SQLite 3.54.1 amalgamation with provenance and SHA-256
  verification. Apple platforms use the system SQLite.
