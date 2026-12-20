# Session extension qualification (issue #71)

Builds the vendored amalgamation a second time with `SQLITE_ENABLE_SESSION` and
`SQLITE_ENABLE_PREUPDATE_HOOK` (target `CSQLiteSession`, which includes
`Sources/CSQLiteSwift/sqlite3.c` unchanged) and tests capture and apply of
changesets on disposable temporary databases. The shipping engine and its compile
options are untouched.

```sh
swift test                                              # CaptureTests, ApplyTests
swift run -c release ChangesetMemory 20000 1000          # <rows> <payload bytes> [insert|update]
```

`ChangesetMemory` reports the session's memory while capturing, the changeset size and
SQLite's heap peak during a one-shot and a streaming apply. Results and decisions are
in [Documentation/RecoveryAndChangesets.md](../../Documentation/RecoveryAndChangesets.md).
