#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# I1 (#72): builds the integrated consumer in its default graph and with each
# of its traits, checks that no graph pulls in another package, runs every scenario in
# release, and writes one JSON report per graph to reports/.
#
#   ./run.sh           against the pinned Swift-SQLite revision (as an outside consumer)
#   ./run.sh --local   against this checkout (only the location changes)
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/integrated-consumer.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp -R "$HERE/Package.swift" "$HERE/Sources" "$WORK/"
PIN=$(sed -n 's/.*revision: "\([0-9a-f]*\)".*/\1/p' "$WORK/Package.swift")
if [ "${1:-}" = "--local" ]; then
  sed -i.bak "s#url: \"https://github.com/ThorFuchs/Swift-SQLite.git\",#name: \"Swift-SQLite\", path: \"$ROOT\",#; /revision:/d" "$WORK/Package.swift"
  rm -f "$WORK/Package.swift.bak"
  grep -q "path: \"$ROOT\"" "$WORK/Package.swift" || { echo "error: could not point the consumer at $ROOT"; exit 1; }
  SOURCE="local checkout $(git -C "$ROOT" rev-parse --short HEAD)$(git -C "$ROOT" diff --quiet HEAD || echo "+changes")"
else
  SOURCE="pinned revision $PIN"
fi
mkdir -p "$HERE/reports"
echo "== Swift-SQLite from $SOURCE; $(swift --version 2>/dev/null | head -1)"

for GRAPH in default Vector Changesets; do
  if [ "$GRAPH" = default ]; then TRAITS=""; else TRAITS="--traits $GRAPH"; fi
  SCRATCH="$WORK/.build-$GRAPH"
  # The graph: Swift-SQLite and nothing below it, with or without the trait.
  # shellcheck disable=SC2086
  swift package --package-path "$WORK" --scratch-path "$SCRATCH" $TRAITS show-dependencies --format json > "$WORK/deps.json"
  python3 - "$WORK/deps.json" "$GRAPH" <<'PY'
import json, sys
deps = json.load(open(sys.argv[1]))["dependencies"]
names = [d["identity"] for d in deps]
nested = [n["identity"] for d in deps for n in d["dependencies"]]
assert names == ["swift-sqlite"] and not nested, (names, nested)
print(f"   graph {sys.argv[2]}: swift-sqlite only, no transitive packages")
PY
  START=$(date +%s)
  # shellcheck disable=SC2086
  swift build --package-path "$WORK" --scratch-path "$SCRATCH" -c release $TRAITS > "$WORK/build.log" 2>&1 || { tail -40 "$WORK/build.log"; exit 1; }
  BIN="$SCRATCH/release/IntegratedConsumer"
  echo "   release build $(( $(date +%s) - START )) s, binary $(( $(wc -c < "$BIN") / 1024 )) KiB"
  CONSUMER_SWIFT_SQLITE="$SOURCE" CONSUMER_TOOLCHAIN="$(swift --version 2>/dev/null | head -1)" "$BIN" --report "$HERE/reports/$GRAPH.json"
done

# The Swift-SQL and Swift-KV adapters in their own graphs, always from their pins: a
# local path for Swift-SQLite would clash with the adapters' URL identity for it.
run_adapter() {  # directory, executable, expected direct and transitive packages
  ADAPTER="$WORK/.build-$1"
  swift package --package-path "$HERE/$1" --scratch-path "$ADAPTER" show-dependencies --format json > "$WORK/deps.json"
  python3 - "$WORK/deps.json" "$1" "$3" <<'PY'
import json, sys
def names(node):
    return {n for d in node["dependencies"] for n in {d["identity"]} | names(d)}
found, expected = names(json.load(open(sys.argv[1]))), set(sys.argv[3].split())
assert found == expected, (found, expected)
print(f"   graph {sys.argv[2]}: {', '.join(sorted(found))} only")
PY
  swift build --package-path "$HERE/$1" --scratch-path "$ADAPTER" -c release > "$WORK/build.log" 2>&1 || { tail -40 "$WORK/build.log"; exit 1; }
  echo "== $1 (pinned)"
  "$ADAPTER/release/$2"
}
run_adapter SQLAdapterGraph SQLAdapterConsumer "swift-sql swift-sqlite"
run_adapter KVAdapterGraph KVAdapterConsumer "swift-json swift-kv swift-kv-sqlite swift-sqlite"
