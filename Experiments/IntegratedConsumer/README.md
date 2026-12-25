# Integrated consumer (issue #72)

An independent SwiftPM package that consumes Swift-SQLite from its public repository
at a fixed revision and exercises the qualified capabilities together: records,
JSONB documents and a scoped key-value mapping in one revision, raw and typed reads,
live record queries, FTS5, vector and hybrid search (trait `Vector`), logical changesets
between two stores (trait `Changesets`), bounded payload
ranges, reconstruction from a backup, and read-only sources. The schema, fixtures and
policies belong to this package.

```sh
./run.sh            # pinned revision: default, Vector and Changesets graphs, release
./run.sh --local    # this checkout instead of the pin
swift run IntegratedConsumer                                   # default graph, debug
swift run --traits Vector --scratch-path .build/vector IntegratedConsumer
```

`SQLAdapterGraph/` is a second, separate consumer: Swift-SQL (trait `SQLiteAdapter`)
builds the fixture's join and time-series report, and the results must equal the
hand-written SQL. It shares the fixture through symlinks and always uses its pins.

`KVAdapterGraph/` is a third consumer, built the same way: Swift-KV's SQLite adapter
(Swift-KV-SQLite) stores two maps next to the fixture's documents, in the same
transactions.

`run.sh` checks that the first three graphs contain Swift-SQLite and nothing else and the
adapter graphs only their pinned packages, records build
time and size, and writes `reports/default.json`, `reports/Vector.json` and
`reports/Changesets.json` (no paths).
The binary exits nonzero if any scenario fails. Results and the capability matrix are
in [Documentation/IntegratedProfile.md](../../Documentation/IntegratedProfile.md).
