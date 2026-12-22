# Page/WAL replication probe (issue #71)

A single SQLiteSwift writer (`ReplicationProbe`) next to Litestream with a file
replica in a fresh temporary directory. `run.sh` measures seed lag, then checks an
interruption (`kill -9`, writes and a checkpoint while down), deletes with a
point-in-time restore, a reseed after losing the replica, and space. Every restore is
verified with recomputed row checksums and `integrityCheck()`. The directory is removed
at the end.

```sh
swift build -c release
LITESTREAM=/path/to/litestream ./run.sh 20000 1000      # [rows] [payload bytes]
```

Litestream isn't part of this package or the shipping graph; install it yourself
(the measurements used 0.5.21). Results and decisions are in
[Documentation/RecoveryAndChangesets.md](../../Documentation/RecoveryAndChangesets.md).
