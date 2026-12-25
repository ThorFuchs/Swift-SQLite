#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Checks the SQLiteChangesets trait's build (ELF and Mach-O): CSQLiteSwiftChangesets
# defines only its csqliteswift_* entry points, references no unprefixed sqlite3*
# symbol, and the prefixed engine defines the session extension.
# Usage: Scripts/check-changesets-engine.sh [debug|release]
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
SCRATCH=.build/changesets
Scripts/generate-isolated-prefix.sh --check
swift build -c "$CONFIG" --traits SQLiteChangesets --scratch-path "$SCRATCH" --target SQLiteSwiftChangesets >/dev/null

if [ "$(uname)" = Darwin ]; then
  cname() { sed -e 's/^_//' -e t -e 's/^/!/'; }
else
  cname() { cat; }
fi
objects() { find "$SCRATCH" -ipath "*$CONFIG*" -name '*.o' | grep -E "/$1(-[a-z]+)?\.build/" || true; }
defined() { for o in $(objects "$1"); do nm -g --defined-only "$o" | awk 'NF == 3 { print $3 }' | cname; done; }
undefined() { for o in $(objects "$1"); do nm -u "$o" | awk '{ print $NF }' | cname; done; }

OTHER=$(defined CSQLiteSwiftChangesets | grep -v '^csqliteswift_' || true)
PLAIN=$(undefined CSQLiteSwiftChangesets | grep -e '^!\{0,1\}sqlite3' -e '^!sqliteswift_' || true)
PLAIN_ENGINE=$(defined CSQLiteSwiftIsolated | grep '^!\{0,1\}sqlite3' || true)
REFERENCES=$(undefined CSQLiteSwiftChangesets | grep -c '^sqliteswift_sqlite3' || true)
SESSION=$(defined CSQLiteSwiftIsolated | grep -c -e '^sqliteswift_sqlite3session_' -e '^sqliteswift_sqlite3change' || true)
echo "CSQLiteSwiftChangesets: $REFERENCES prefixed engine references; engine: $SESSION session definitions"
if [ -n "$OTHER$PLAIN$PLAIN_ENGINE" ] || [ "$REFERENCES" -eq 0 ] || [ "$SESSION" -eq 0 ]; then
  printf '%s\n' "$OTHER" "$PLAIN" "$PLAIN_ENGINE" >&2
  echo "CHANGESETS ENGINE CHECK FAILED" >&2; exit 1
fi
echo "CHANGESETS ENGINE OK"
