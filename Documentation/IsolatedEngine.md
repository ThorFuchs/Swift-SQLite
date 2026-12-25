# Isolated engine (`IsolatedEngine` trait)

By default SQLiteSwift uses the vendored SQLite amalgamation on Linux and the
system SQLite on Apple platforms. The opt-in `IsolatedEngine` package trait links
the vendored engine on every platform, with every external symbol renamed from
`sqlite3_*` to `sqliteswift_sqlite3_*`. A process can then also load another SQLite
(the system library, or one linked by another package) without either copy
interposing the other, and Apple platforms get the same engine and compile options
as Linux.

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "1.9.0", traits: ["IsolatedEngine"])
```

```text
swift test --traits IsolatedEngine --scratch-path .build/isolated
```

The trait is off by default and adds no package dependency. The public API is the
same with and without it.

## How it works

- `Sources/CSQLiteSwiftIsolated/engine.c` compiles the unmodified
  `Sources/CSQLiteSwift/sqlite3.c` after `isolated_prefix.h`, which defines each of
  the engine's external symbols to its prefixed name. The compile options are
  those of the Linux build (`amalgamationDefines` in `Package.swift`). The headers list
  336 names: 271 that this trait's engine defines, and 65 of the session extension, which
  only the `SQLiteChangesets` trait compiles in.
- `include/isolated_extname.h` holds one `#pragma redefine_extname` per symbol. The
  module header includes it before the unchanged `sqlite3.h`, so Swift keeps calling
  `sqlite3_open_v2` and the linker sees `sqliteswift_sqlite3_open_v2`. Swift takes
  these names literally, so on Apple platforms the header names the Mach-O symbol
  with its leading `_`.
- The headers are reached through symlinks in `Sources/CSQLiteSwiftIsolated/vendor`.
  Through `Sources/CSQLiteSwift/include`, Clang would attribute them to the
  `CSQLiteSwift` module and import its unrenamed declarations. For the same reason
  no SQLiteSwift source imports `CSQLiteSwift` while the trait is on; the Linux
  thread-naming helpers are declared through the same module.
- With the trait, `Sources/CSQLiteSwift/shim.c` compiles nothing, so no unprefixed
  copy is linked. `CSQLiteSwiftSupport` calls `sqliteswift_sqlite3_db_config`.
  The vendored `sqlite3.c` and `sqlite3.h` stay byte-identical
  (`Scripts/verify-amalgamation.sh`).

Both prefix headers are generated from the amalgamation by
`Scripts/generate-isolated-prefix.sh`, never during a build. Run it after every
amalgamation update; `--check` fails if the committed headers are out of date.

## Checks

- `Scripts/check-isolated-engine.sh` runs the generator check, builds with the
  trait and checks with `nm` (ELF and Mach-O) that the prefixed engine defines only
  prefixed symbols, that `CSQLiteSwift` defines no unprefixed one, and that
  `CSQLiteSwiftSupport` and every `SQLiteSwift` object reference only prefixed ones.
- `IsolatedEngineTests` (compiled only with the trait) reads the engine's version
  back through SQLiteSwift and compares it with the vendored header, then loads the
  system SQLite into the same process and uses both engines side by side: each keeps its
  own transactions and its own soft heap limit. The two engines never open the same file.
- CI runs both on Linux (x86_64, arm64) and on the GitHub-hosted macOS job, along
  with the full suite under the trait.

Measured on Linux x86_64 with Swift 6.4.2: the full suite passes with the trait in
debug, release and under ThreadSanitizer; the inventory shows 271 prefixed and 0
unprefixed definitions, 79 prefixed and 0 unprefixed references from SQLiteSwift;
the system SQLite 3.45.1 loads next to the vendored 3.55.0.

## Recommendation per platform

"Go" means the opt-in trait is qualified on that platform. The default engine stays as
it is everywhere.

| Platform | Decision | Evidence |
| --- | --- | --- |
| Linux x86_64, arm64 | go | Full suite and symbol checks in CI, ThreadSanitizer on x86_64. Same size, memory and latency as the default engine. |
| macOS arm64 | go | Full suite and symbol checks in CI. Adds about 0.9 MiB to a release executable; latency ranges overlap those of the system SQLite. |
| iOS simulator arm64 | go | Full suite in debug and release on iOS 27.2. |
| iOS device | hold | Builds in release. Nothing has run on a device, and size and latency are not measured. |
| Other Apple platforms, macOS x86_64 | hold | Not tested. |

Choose the trait when an app needs the same SQLite version and options on every platform,
strict double-quoted strings (`DQS=0`) on Apple platforms, or a product that requires it
(`SQLiteVector`, `SQLiteChangesets`). Otherwise the system SQLite keeps the app smaller
and receives Apple's updates. `Scripts/compare_engines.py` measures size, build time, memory and
latency; the results are in [Benchmarks.md](Benchmarks.md).

## Not yet covered

- A run on an iOS device.
- The stricter compile options the roadmap lists for this engine
  (`OMIT_SHARED_CACHE`, `DEFAULT_FOREIGN_KEYS=1`, `MAX_MMAP_SIZE=0`). The trait uses
  the Linux options so both platforms run the engine the suite already covers.
- A vendorable engine closure for consumers that copy the engine into their own C
  target.
