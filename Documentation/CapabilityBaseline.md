# Capability baseline (P0)

`Tests/SQLiteSwiftTests/ProfileBaselineTests.swift` measures what the SQLite engine
behind SQLiteSwift actually does. Every probe runs real SQL through the package's own
connections on a temporary database, so the result describes the engine linked into
this process, not an installed `sqlite3` command. Compile options are recorded, but
only observed behavior counts as support. Tracking issue: #63.

## Run it

```text
swift test --filter ProfileBaselineTests
SQLITE_PROFILE_REPORT=capability-report.json swift test --filter ProfileBaselineTests
swift test -c release --scratch-path .build/profile-release --filter ProfileBaselineTests
```

The second form writes the JSON report to the named file. Every run also prints the
report on one line prefixed with `capability-report:`, so CI logs carry it. The
report contains no paths, host names or user data.

## Statuses

| Status | Meaning |
| --- | --- |
| `pass` | Observed working through SQLiteSwift |
| `unsupported` | The engine lacks it (no such function or module, or the strict behavior is absent) |
| `denied` | SQLiteSwift's authorizer refused it: not observable on that connection, not proven missing |
| `fail` | It answered, but not as the profile requires |

The `summary` separates `asserted` (defines from `Package.swift` and the vendored
version, whose file hashes `Scripts/verify-amalgamation.sh` checks), `observed`,
`denied`, `missing`, `failed` and `unmeasured` (capabilities this harness does not
probe yet). A profile is satisfied only when every required capability is `pass`;
`require(_:)` throws `ProfileUnsatisfied` with the missing names, never falls back.

| Profile | Requires |
| --- | --- |
| `operational` | STRICT tables, foreign keys (writer; readers are `query_only`), disabled double-quoted string literals, bindings, total ordering, joins with GROUP BY, recursive CTEs, window functions, JSON text, JSONB, FTS5, row and byte limits, instruction and deadline budgets, blocked extension loading |
| `hybridSearch` | `operational` plus SQLite-Vector (#66); the negative control until an engine provides it |

On Linux the tests assert that the runtime version and source ID equal the vendored
`sqlite3.h`, that the manifest defines appear in `PRAGMA compile_options`, and that
`operational` is satisfied. Apple platforms link the system SQLite; there the tests
record the result instead of assuming it.

## Measured hosts

| Host | Toolchain | Configuration | Engine | `operational` | Missing |
| --- | --- | --- | --- | --- | --- |
| Linux x86_64 (Ubuntu 24.04) | Swift 6.4.2 | debug, release, TSan | vendored 3.54.1 | satisfied | `sqliteVector` |
| Linux arm64 | Swift 6.4 (CI) | debug | vendored 3.54.1 | satisfied | `sqliteVector` |
| macOS arm64 (macos-26, GitHub-hosted) | Swift 6.4 (CI) | debug | system 3.51.0 | not satisfied: `dqsDisabled` | `dqsDisabled`, `percentile`, `sqliteVector` |
| iOS 27.2 simulator arm64 (iPhone 18 Pro Max) | Xcode 27.2, Swift 6.4.2 (CI) | debug, release | system 3.54.0 | not satisfied: `dqsDisabled` | `dqsDisabled`, `sqliteVector` |
| iOS 27.2 simulator arm64, `IsolatedEngine` | Xcode 27.2, Swift 6.4.2 (CI) | debug, release | vendored 3.55.0 | satisfied | `sqliteVector` |
| iOS device | Xcode 27.2, Swift 6.4.2 (CI) | release | | built, not run | |

Under ThreadSanitizer on Linux the probe and the full suite pass with the CI
suppressions (`TSAN_OPTIONS=suppressions=.github/tsan-linux.supp`); without them TSan
reports SQLite's documented benign `unixOpen` race, as it does on unchanged `main`.

On macOS the system SQLite is built with `DQS=3`: double-quoted strings that name no
column become string literals in DML and DDL. The same probes otherwise pass, and
the session extension is compiled in there, unlike the vendored Linux build. On
the same host the `mathFunctions` and `rtree` probes pass, while `percentile` is
`unsupported` (no `median`): Apple's system SQLite 3.51.0 is not compiled with
`SQLITE_ENABLE_PERCENTILE`. The `IsolatedEngine` trait provides it there.

The vendored engine is compiled with `SQLITE_ENABLE_MATH_FUNCTIONS`,
`SQLITE_ENABLE_PERCENTILE` and `SQLITE_ENABLE_RTREE`. The `rtree`, `mathFunctions`
and `percentile` probes record these capabilities; no profile requires them.

On the iOS simulator the full test suite passes with the system SQLite, with
`IsolatedEngine` and with `SQLiteVector`, in debug and release
(`Scripts/test_ios_simulator.py`, workflow "Apple runtime"). Apple's SQLite 3.54.0 there
has `percentile`, unlike 3.51.0 on the macOS host above.

A build is not a runtime measurement. Linux results say nothing about Apple's system
SQLite.

## Sample (Linux x86_64, debug, abridged)

```json
{
  "schema": "swift-sqlite.capability-report",
  "schemaVersion": 1,
  "build": {
    "architecture": "x86_64",
    "compiler": "6.4",
    "configuration": "debug",
    "environment": "native",
    "platform": "linux"
  },
  "engine": {
    "compileOptions": [
      "ATOMIC_INTRINSICS=1",
      "COMPILER=clang-21.0.0",
      "DEFAULT_AUTOVACUUM",
      "DEFAULT_CACHE_SIZE=-2000",
      "DEFAULT_FILE_FORMAT=4",
      "DEFAULT_JOURNAL_SIZE_LIMIT=-1",
      "…"
    ],
    "expected": {
      "hashesCheckedBy": "Scripts/verify-amalgamation.sh",
      "sourceID": "2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76",
      "sqlite3.c.sha256": "0c657666d819f261cc4007526ad57e1669de9949df7a8ea847aa284a2bf0ee52",
      "sqlite3.h.sha256": "d6c84557261893439b341d2e6c35187ae3ea24fbfd843ad94616f72d89242b8c",
      "version": "3.54.1"
    },
    "linkage": "vendored-amalgamation",
    "manifestDefines": [
      "THREADSAFE=1",
      "DQS=0",
      "DEFAULT_MEMSTATUS=0",
      "OMIT_LOAD_EXTENSION",
      "OMIT_DEPRECATED",
      "ENABLE_API_ARMOR",
      "MAX_EXPR_DEPTH=1000",
      "ENABLE_FTS5",
      "ENABLE_MATH_FUNCTIONS",
      "ENABLE_PERCENTILE",
      "ENABLE_RTREE"
    ],
    "matchesVendored": true,
    "sourceID": "2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76",
    "sqlFunctionsAgree": true,
    "version": "3.54.1"
  },
  "settings": {
    "autoVacuum": "NONE",
    "busyTimeoutMilliseconds": 5000,
    "foreignKeys": true,
    "journalMode": "wal",
    "maxLength": 16777216,
    "mmapSize": 0,
    "pageSize": 4096,
    "readerForeignKeys": false,
    "readerQueryOnly": true,
    "synchronous": 2,
    "trustedSchema": false
  },
  "summary": {
    "asserted": [
      "define:THREADSAFE=1",
      "define:DQS=0",
      "define:DEFAULT_MEMSTATUS=0",
      "define:OMIT_LOAD_EXTENSION",
      "define:OMIT_DEPRECATED",
      "define:ENABLE_API_ARMOR",
      "define:MAX_EXPR_DEPTH=1000",
      "define:ENABLE_FTS5",
      "define:ENABLE_MATH_FUNCTIONS",
      "define:ENABLE_PERCENTILE",
      "define:ENABLE_RTREE",
      "vendored:3.54.1"
    ],
    "denied": [
      "confinedDiagnostics"
    ],
    "failed": [],
    "missing": [
      "sqliteVector"
    ],
    "observed": [
      "bindings",
      "dqsDisabled",
      "extensionLoadingBlocked",
      "foreignKeys",
      "fts5",
      "joinGroupBy",
      "jsonText",
      "jsonb",
      "mathFunctions",
      "operationBudget",
      "percentile",
      "recursiveCTE",
      "resultLimits",
      "rtree",
      "stableOrder",
      "strictTables",
      "windowFunctions"
    ],
    "unmeasured": [
      "sessionExtension",
      "incrementalBlobIO",
      "isolatedEngine",
      "vectorQuantization"
    ]
  },
  "profiles": {
    "hybridSearch": {
      "satisfied": false,
      "missing": [
        "sqliteVector"
      ]
    },
    "operational": {
      "satisfied": true,
      "missing": []
    }
  },
  "features": {
    "jsonb": {
      "evidence": "jsonb() is a BLOB, json(jsonb(x)) == x, json_valid(...,8), path on JSONB",
      "status": "pass"
    },
    "fts5": {
      "evidence": "MATCH + bm25 ranking, order 2;1",
      "status": "pass"
    },
    "confinedDiagnostics": {
      "evidence": "not authorized: PRAGMA compile_options is not permitted by the connection's confinement; effectiveSettings() readback still available (44 options)",
      "status": "denied"
    },
    "sqliteVector": {
      "evidence": "SQLite error: no such function: vector_version (code 1)",
      "status": "unsupported"
    }
  }
}
```
