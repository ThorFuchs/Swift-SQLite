#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# S1 (#71): page/WAL replication with Litestream and a disposable local file replica.
# Usage: LITESTREAM=/path/to/litestream ./run.sh [rows] [payload bytes]
# Needs a release build of ReplicationProbe (swift build -c release). Everything lives
# in a fresh temporary directory, which is removed at the end.
set -euo pipefail
LS=${LITESTREAM:-litestream}
DEADLINE=$((SECONDS + 600))   # never wait forever for a replica
ROWS=${1:-5000}
SIZE=${2:-1000}
PROBE="$(cd "$(dirname "$0")" && pwd)/.build/release/ReplicationProbe"
WORK=$(mktemp -d)
trap 'kill $LSPID 2>/dev/null || true; rm -rf "$WORK"' EXIT
DB=$WORK/app.sqlite
REPLICA=$WORK/replica
cat > "$WORK/litestream.yml" <<YML
dbs:
  - path: $DB
    monitor-interval: 100ms
    replica:
      type: file
      path: $REPLICA
      sync-interval: 200ms
YML
start() { "$LS" replicate -config "$WORK/litestream.yml" > "$WORK/litestream.log" 2>&1 & LSPID=$!; }
restore() { rm -f "$1" "$1-wal" "$1-shm"; "$LS" restore -config "$WORK/litestream.yml" -o "$1" "${@:2}" "$DB" > "$WORK/restore.log" 2>&1; }
now() { date +%s.%N; }
bytes() { du -sb "$1" | cut -f1; }
logical=0

echo "== litestream $("$LS" version), $ROWS rows x $SIZE B"
"$PROBE" check "$DB" > /dev/null                         # create the schema first
start
t0=$(now); "$PROBE" insert "$DB" 0 "$ROWS" "$SIZE"; t1=$(now)
logical=$((logical + ROWS * SIZE))
# Lag: how long after the last commit until a restore contains every row.
until restore "$WORK/r.sqlite" 2>/dev/null && "$PROBE" check "$WORK/r.sqlite" | grep -q "rows=$ROWS "; do (( SECONDS < DEADLINE )) || { echo "timed out"; exit 1; }; sleep 0.1; done
t2=$(now)
echo "seed:      write $(echo "$t1 - $t0" | bc) s; replica complete $(echo "$t2 - $t1" | bc) s after the last commit"
echo "           restored: $("$PROBE" check "$WORK/r.sqlite")"

# Interruption: kill -9 Litestream, keep writing (with the app's own checkpoints), restart.
kill -9 $LSPID; wait $LSPID 2>/dev/null || true
"$PROBE" insert "$DB" "$ROWS" "$ROWS" "$SIZE"; logical=$((logical + ROWS * SIZE))
"$PROBE" checkpoint "$DB" truncate
start
until restore "$WORK/r.sqlite" 2>/dev/null && "$PROBE" check "$WORK/r.sqlite" | grep -q "rows=$((2 * ROWS)) "; do (( SECONDS < DEADLINE )) || { echo "timed out"; exit 1; }; sleep 0.2; done
echo "interrupt: after kill -9, writes and a TRUNCATE checkpoint while down: $("$PROBE" check "$WORK/r.sqlite")"

# Point in time before the deletes.
sleep 1.5; before_delete=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ); sleep 1.5
"$PROBE" delete "$DB" 0 "$ROWS"
until restore "$WORK/r.sqlite" 2>/dev/null && "$PROBE" check "$WORK/r.sqlite" | grep -q "rows=$ROWS "; do (( SECONDS < DEADLINE )) || { echo "timed out"; exit 1; }; sleep 0.2; done
echo "delete:    latest restore has the delete: $("$PROBE" check "$WORK/r.sqlite")"
if restore "$WORK/pit.sqlite" -timestamp "$before_delete"; then
  echo "           restore to $before_delete: $("$PROBE" check "$WORK/pit.sqlite")"
else
  echo "           restore to $before_delete failed: $(tail -2 "$WORK/restore.log")"
fi

# Reseed: lose the replica entirely while running.
kill $LSPID; wait $LSPID 2>/dev/null || true
rm -rf "$REPLICA"
start
"$PROBE" insert "$DB" $((2 * ROWS)) 100 "$SIZE"; logical=$((logical + 100 * SIZE))
until restore "$WORK/r.sqlite" 2>/dev/null && "$PROBE" check "$WORK/r.sqlite" | grep -q "rows=$((ROWS + 100)) "; do (( SECONDS < DEADLINE )) || { echo "timed out"; exit 1; }; sleep 0.2; done
echo "reseed:    replica deleted and rebuilt: $("$PROBE" check "$WORK/r.sqlite")"
echo "           source: $("$PROBE" check "$DB")"
kill $LSPID; wait $LSPID 2>/dev/null || true

db_bytes=$(( $(bytes "$DB") ))
echo "space:     database $((db_bytes / 1048576)) MiB, replica $(( $(bytes "$REPLICA") / 1048576 )) MiB (after reseed), logical payload written $((logical / 1048576)) MiB"
grep -iE "error|warn" "$WORK/litestream.log" | head -5 || true
