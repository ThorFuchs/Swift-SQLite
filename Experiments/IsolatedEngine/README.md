# Isolated engine experiment (P1, #64)

Proves that the repository's vendored SQLite can run under SQLiteSwift with every
external C symbol prefixed, next to the platform's own `libsqlite3` in one process.
This is a separate package outside the shipping graph. It changes no vendored
file, no default, no trait and no compiler flag of the root package.

## How it is built

- `Scripts/generate-prefix.sh` compiles the unmodified `Sources/CSQLiteSwift/sqlite3.c`
  once with the root manifest's defines, lists every external definition with `nm`
  (269 symbols, all `sqlite3*`), and writes two generated headers:
  `private/isolated_prefix.h` (`#define sqlite3_x sqliteswift_sqlite3_x`, used when
  the engine and the db_config wrapper compile) and `include/isolated_extname.h`
  (`#pragma redefine_extname`, used by callers). `--check` fails if the committed
  headers are stale.
- `Sources/CSQLiteSwift` has the same module name as the root target. Its module
  header applies the pragmas and then includes the unchanged `sqlite3.h`, so Swift
  keeps calling `sqlite3_open_v2` while the linker binds `sqliteswift_sqlite3_open_v2`.
- `Sources/CSQLiteSwiftSupport` compiles the root `support.c` with the prefix map.
  Otherwise its own `sqlite3_db_config` prototype would bind to whichever engine the
  linker finds first.
- `Sources/SQLiteSwift`, `Sources/SQLiteSwiftTesting` and `Tests/SQLiteSwiftTests`
  are symlinks to the root sources, unchanged.
- `Sources/CSystemSQLite` links the platform's `libsqlite3`. `Coexistence` uses both
  engines in one process, always on separate files: two SQLite libraries must never
  open the same file, because each keeps its own POSIX lock bookkeeping.

```text
cd Experiments/IsolatedEngine
Scripts/generate-prefix.sh --check
swift run -c release Coexistence          # JSON report, exit 1 on a failed check
swift test                                # the root SQLiteSwiftTests on the prefixed engine
Scripts/inventory.sh release              # nm inventory of objects and the final binary
```

## Results: Linux x86_64, Ubuntu 24.04, Swift 6.4.2

| Proof | Result |
| --- | --- |
| Prefix map regenerates identically | OK, 269 symbols |
| Engine object | 269 prefixed definitions, 0 unprefixed |
| db_config wrapper | references only `sqliteswift_sqlite3_db_config` |
| SQLiteSwift objects | 0 unprefixed references (debug and release) |
| Final binary | 0 unprefixed `sqlite3` definitions; its 12 unprefixed references resolve to `libsqlite3.so.0` (the system wrapper) |
| Root `SQLiteSwiftTests` on the prefixed engine | 181 passed in debug, release and ThreadSanitizer (with the CI suppressions) |
| Coexistence, debug and release | 8 of 8 checks pass |
| Engine object size | 950,963 bytes of text, the same as the shipping Linux build: prefixing costs nothing |
| Probe process | about 25 MiB max RSS, 0.14 s wall time (release) |

The coexistence checks:

- **Identity:** isolated 3.54.1 with the vendored source ID; system 3.45.1.
- **Routing:** the compile options read through SQLiteSwift show
  `OMIT_LOAD_EXTENSION` and `DQS=0`; the system library has neither.
- **Separate global state:** a soft heap limit set through the system library leaves
  the isolated engine's limit at 0.
- **Independent transactions:** the system library commits while an isolated write
  transaction is open, and the isolated rollback leaves the system's row in place.
- **Module visibility:** R*Tree exists in the system library and not in the
  isolated engine. `load_extension()` does not exist in the isolated engine.
- **Features:** JSONB and FTS5 work through the public Swift surface.

## Per platform

| Platform | Status | Why |
| --- | --- | --- |
| Linux x86_64 | **go** for the experiment | everything above |
| Linux arm64 | hold | not run yet; needs a CI job or host |
| macOS arm64 | hold | SQLiteSwift imports the system `SQLite3` module on Apple platforms (`#if os(Linux)`), so a symlinked build would not use the candidate. Needs the root source change below, then the same proofs with Mach-O `nm` (leading `_`) |
| iOS simulator, device | hold | same as macOS, plus runtime lanes that CI does not have today |

## Minimal opt-in packaging proposal (not implemented)

1. A package trait `IsolatedEngine`, default off, as ROADMAP.md describes.
2. In SQLiteSwift, select the C module with `#if os(Linux) || IsolatedEngine`
   instead of `#if os(Linux)`. That is a one-line change per file that imports SQLite,
   with no API change.
3. With the trait, `CSQLiteSwift` compiles on Apple platforms too, with the generated
   prefix headers and the strict defines. `CSQLiteSwiftSupport` stops linking the
   system `sqlite3` and binds to the prefixed wrapper.
4. The symbol inventory and coexistence checks run in CI for every trait tuple.

Adding a trait is a product decision for the owner; this experiment only shows that
the mechanism holds on Linux.
