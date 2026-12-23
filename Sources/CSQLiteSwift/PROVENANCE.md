# SQLite amalgamation provenance

| Field | Value |
| --- | --- |
| Product | SQLite amalgamation |
| Version | 3.55.0 (`SQLITE_VERSION_NUMBER` 3055000) |
| Source URL | https://sqlite.org/2026/sqlite-amalgamation-3550000.zip |
| Archive SHA3-256 (as published on sqlite.org/download.html) | `d1ae05ff834bde94ce8d795034d3727ea12fae09711b96703539ba580b824214` |
| Archive SHA-256 | `c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782` |
| `sqlite3.c` SHA-256 | `d16663a4682aed21b2e595c68d94758b94c1efba655636093cf18f12b4c1df5a` |
| `include/sqlite3.h` SHA-256 | `40f64c4288bb9ec835d5f8926bfcbb610e715af625d4041a4d82beaaa3945ed6` |
| Retrieved | 2026-12-23 |
| License | Public domain (see below) |

## What is vendored

- `sqlite3.c` and `include/sqlite3.h` are byte-for-byte copies from the archive.
  They are not modified. `Scripts/verify-amalgamation.sh` checks both hashes, and CI
  runs it.
- `shell.c` and `sqlite3ext.h` from the same archive are not vendored. The package
  does not build the CLI or loadable extensions.
- `shim.c` is original to this package. It includes `sqlite3.c` only when
  `__linux__` is defined. Apple platforms link the system SQLite (`import SQLite3`).
- Compile options are preprocessor defines in `Package.swift` (`cSettings`). The
  package has no `unsafeFlags`.

## Public-domain notice

The SQLite source code is in the public domain. The amalgamation's own header reads:

> The author disclaims copyright to this source code. In place of a legal notice,
> here is a blessing: May you do good and not evil. May you find forgiveness for
> yourself and forgive others. May you share freely, never taking more than you give.

See https://sqlite.org/copyright.html.

## Updating

1. Download the new amalgamation zip from https://sqlite.org/download.html into an
   empty scratch directory.
2. Check its SHA3-256 against the value on the download page.
3. Copy `sqlite3.c` and `sqlite3.h` without changes, then update this table, the
   hashes in `Scripts/verify-amalgamation.sh`, `THIRD_PARTY_NOTICES.md` and the
   CHANGELOG.
