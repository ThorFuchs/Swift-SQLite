#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Symbol inventory for the IsolatedEngine trait (ELF and Mach-O). Checks that the
# committed prefix headers match the vendored amalgamation, builds with the trait,
# and checks with nm that
#   1. the prefixed engine object defines only sqliteswift_sqlite3_* symbols;
#   2. no CSQLiteSwift object defines an unprefixed sqlite3_* symbol;
#   3. the db_config wrapper and every SQLiteSwift object reference only prefixed ones.
# Usage: Scripts/check-isolated-engine.sh [debug|release]
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
SCRATCH=.build/isolated
Scripts/generate-isolated-prefix.sh --check
swift build -c "$CONFIG" --traits IsolatedEngine --scratch-path "$SCRATCH" --target SQLiteSwift >/dev/null

# Mach-O prefixes C names with "_"; strip it so both formats compare alike. A Mach-O
# name without it is not a C symbol (for example a literal asm label), so it is
# marked with "!" and never counts as a match.
if [ "$(uname)" = Darwin ]; then
  cname() { sed -e 's/^_//' -e t -e 's/^/!/'; }
else
  cname() { cat; }
fi
defined() { nm -g --defined-only "$1" | awk 'NF == 3 { print $3 }' | cname; }
undefined() { nm -u "$1" | awk '{ print $NF }' | cname; }
objects() { find "$SCRATCH" -ipath "*$CONFIG*" -name '*.o' | grep -E "/$1(-[a-z]+)?\.build/" || true; }

fail=0
ENGINE=$(objects CSQLiteSwiftIsolated)
[ -n "$ENGINE" ] || { echo "no CSQLiteSwiftIsolated objects in $SCRATCH" >&2; exit 1; }
prefixed=0; plain=0
for o in $ENGINE; do
  prefixed=$((prefixed + $(defined "$o" | grep -c '^sqliteswift_sqlite3' || true)))
  plain=$((plain + $(defined "$o" | grep -c '^sqlite3' || true)))
done
echo "prefixed engine: $prefixed prefixed definitions, $plain unprefixed"
[ "$plain" -eq 0 ] && [ "$prefixed" -gt 0 ] || fail=1

plain=0
for o in $(objects CSQLiteSwift); do plain=$((plain + $(defined "$o" | grep -c '^sqlite3' || true))); done
echo "CSQLiteSwift: $plain unprefixed definitions"
[ "$plain" -eq 0 ] || fail=1

for target in CSQLiteSwiftSupport SQLiteSwift; do
  refs=0; plain=0
  for o in $(objects "$target"); do
    refs=$((refs + $(undefined "$o" | grep -c '^sqliteswift_sqlite3' || true)))
    plain=$((plain + $(undefined "$o" | grep -c '^!\{0,1\}sqlite3' || true)))
    plain=$((plain + $(undefined "$o" | grep -c '^!sqliteswift_sqlite3' || true)))
  done
  echo "$target: references $refs prefixed, $plain unprefixed"
  [ "$plain" -eq 0 ] && [ "$refs" -gt 0 ] || fail=1
done
[ "$fail" -eq 0 ] && echo "ISOLATED ENGINE OK" || { echo "ISOLATED ENGINE CHECK FAILED" >&2; exit 1; }
