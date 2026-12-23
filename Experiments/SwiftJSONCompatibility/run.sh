#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Resolves, builds and tests the four graphs of issue #89, each in its own copy with its
# own scratch path and no earlier Package.resolved, and prints one matrix row per graph.
#
#   ./run.sh                    the pinned Swift-SQLite revision, as an outside consumer
#   ./run.sh --local            this checkout (only the location changes)
#   ./run.sh --release 1.7.0    a published release, for the "before" matrix; never fails
#   ./run.sh --local --build-only [swift build arguments]
#                               compile only, for example for the iOS simulator
#
# The matrix, every Package.resolved and the logs are written to reports/.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SWIFT="${SWIFT:-swift}"
MODE=pinned; RELEASE=""; BUILD_ONLY=""
case "${1:-}" in
  --local) MODE=local; shift ;;
  --release) MODE=release; RELEASE="$2"; shift 2 ;;
esac
if [ "${1:-}" = "--build-only" ]; then BUILD_ONLY=1; shift; fi
WORK="$(mktemp -d "${TMPDIR:-/tmp}/swift-json-compatibility.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
REPORTS="$HERE/reports/$MODE$RELEASE${BUILD_ONLY:+-build}"
rm -rf "$REPORTS"; mkdir -p "$REPORTS"
URL='url: "https://github.com/ThorFuchs/Swift-SQLite.git", revision: "[0-9a-f]*"'
FAILED=0

# graph NAME SOURCE [JSON-VERSION]: NAME names the row, SOURCE the manifest.
graph() {
  NAME=$1; DIR="$WORK/$NAME"; LOG="$REPORTS/$NAME.log"
  mkdir -p "$DIR/Tests"
  cp "$HERE/Graphs/$2/Package.swift" "$DIR/"
  cp -R "$HERE/Tests/$(sed -n 's/.*testTarget(name: "\([A-Za-z]*\)".*/\1/p' "$DIR/Package.swift")" "$DIR/Tests/"
  case $MODE in
    local) sed -i.bak "s#$URL#name: \"Swift-SQLite\", path: \"$ROOT\"#" "$DIR/Package.swift" ;;
    release) sed -i.bak "s#$URL#url: \"https://github.com/ThorFuchs/Swift-SQLite.git\", exact: \"$RELEASE\"#" "$DIR/Package.swift" ;;
  esac
  [ -z "${3:-}" ] || sed -i.bak "s#Swift-JSON.git\", exact: \"[0-9.]*\"#Swift-JSON.git\", exact: \"$3\"#" "$DIR/Package.swift"
  rm -f "$DIR/Package.swift.bak"
  set_result() { printf '| %s | %s | %s |\n' "$NAME" "$1" "$2" | tee -a "$REPORTS/matrix.md"; }

  if ! "$SWIFT" package --package-path "$DIR" --scratch-path "$DIR/.build" resolve > "$LOG" 2>&1; then
    # Only a resolver verdict counts as a conflict; a network error doesn't.
    if grep -q "could not be resolved because" "$LOG"; then
      if grep -q "incompatible tools version" "$LOG"; then WHY="needs a newer toolchain"; else WHY="version conflict"; fi
    else WHY="did not resolve (network or tool error, see the log)"; fi
    set_result "$WHY" "not run"; FAILED=1; return 0
  fi
  cp "$DIR/Package.resolved" "$REPORTS/$NAME.resolved.json" 2>/dev/null || true   # none for a path-only graph
  "$SWIFT" package --package-path "$DIR" --scratch-path "$DIR/.build" show-dependencies --format json > "$DIR/graph.json" 2>> "$LOG"
  PINS="$(python3 - "$DIR/graph.json" <<'PY'
import json, sys
root = json.load(open(sys.argv[1]))
def show(p): return p["identity"] + ("" if p["version"] == "unspecified" else " " + p["version"])
print(", ".join(show(p) + (" (uses " + ", ".join(show(c) for c in p["dependencies"]) + ")" if p["dependencies"] else "") for p in root["dependencies"]))
PY
)"
  # Graphs A and B leave the trait off, so Swift-SQLite itself must not depend on anything.
  case "$2$PINS" in A*uses*|B*uses*) set_result "$PINS" "FAILED: unexpected dependency"; FAILED=1; return 0 ;; esac
  if [ -n "$BUILD_ONLY" ]; then
    if "$SWIFT" build --build-tests --package-path "$DIR" --scratch-path "$DIR/.build" $ARGUMENTS >> "$LOG" 2>&1; then
      set_result "$PINS" "builds"; else set_result "$PINS" "FAILED: build"; FAILED=1; tail -30 "$LOG"; fi
    return 0
  fi
  if "$SWIFT" test --package-path "$DIR" --scratch-path "$DIR/.build" >> "$LOG" 2>&1; then
    set_result "$PINS" "passed"; else set_result "$PINS" "FAILED: build or test"; FAILED=1; grep -E "error:|recorded an issue" "$LOG" | head -20; tail -40 "$LOG"; fi
}
ARGUMENTS="$*"

{ echo "Swift-SQLite: $MODE $RELEASE; $("$SWIFT" --version 2>/dev/null | head -1)"; echo; echo "| Graph | Resolved | Result |"; echo "| --- | --- | --- |"; } | tee "$REPORTS/matrix.md"
graph A A
graph B B
# D runs before C and leaves a database written with Swift-JSON 1.x for C to read.
[ -n "$BUILD_ONLY" ] || export HANDOVER_WRITE="$WORK/handover.sqlite"
graph D D
unset HANDOVER_WRITE
if [ -f "$WORK/handover.sqlite" ]; then export HANDOVER_READ="$WORK/handover.sqlite"; fi
graph C C
unset HANDOVER_READ
# Swift-JSON 1.10.0, the lower bound, declares Swift tools 6.4.
if "$SWIFT" --version 2>/dev/null | grep -Eq "Swift version (6\.[0-3])([. ]|$)"; then
  echo "| D-floor | Swift-JSON 1.10.0 needs Swift 6.4 | not run |" | tee -a "$REPORTS/matrix.md"
else graph D-floor D 1.10.0; fi
[ "$MODE" = release ] || exit $FAILED
