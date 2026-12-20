#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Checks the SQLiteVector trait's build (ELF and Mach-O):
#   1. the vendored SQLite-Vector files match PROVENANCE.md;
#   2. vector_symbols.h covers every symbol this architecture defines;
#   3. after a build with the trait, CSQLiteSwiftVector defines only sqliteswift_*
#      symbols and its three csqliteswift_vector_* entry points, and references no
#      unprefixed sqlite3_* symbol.
# Usage: Scripts/check-vector-engine.sh [debug|release]
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
SCRATCH=.build/vector
Scripts/verify-vector-vendor.sh
Scripts/generate-vector-prefix.sh --check
swift build -c "$CONFIG" --traits SQLiteVector --scratch-path "$SCRATCH" --target SQLiteSwiftVector >/dev/null

if [ "$(uname)" = Darwin ]; then
  cname() { sed -e 's/^_//' -e t -e 's/^/!/'; }
else
  cname() { cat; }
fi
OBJECTS=$(find "$SCRATCH" -ipath "*$CONFIG*" -name '*.o' | grep -E "/CSQLiteSwiftVector(-[a-z]+)?\.build/" || true)
[ -n "$OBJECTS" ] || { echo "no CSQLiteSwiftVector objects in $SCRATCH" >&2; exit 1; }

DEFINED=$(for o in $OBJECTS; do nm -g --defined-only "$o" | awk 'NF == 3 { print $3 }' | cname; done | LC_ALL=C sort -u)
UNDEFINED=$(for o in $OBJECTS; do nm -u "$o" | awk '{ print $NF }' | cname; done | LC_ALL=C sort -u)
OTHER=$(printf '%s\n' "$DEFINED" | grep -v -e '^sqliteswift_' -e '^csqliteswift_vector_' -e '^$' || true)
PLAIN=$(printf '%s\n' "$UNDEFINED" | grep -e '^!\{0,1\}sqlite3' -e '^!sqliteswift_' || true)
echo "CSQLiteSwiftVector: $(printf '%s\n' "$DEFINED" | grep -c '^sqliteswift_' || true) prefixed definitions," \
  "$(printf '%s\n' "$UNDEFINED" | grep -c '^sqliteswift_sqlite3' || true) prefixed engine references"
fail=0
if [ -n "$OTHER" ]; then echo "unprefixed definitions:" >&2; printf '%s\n' "$OTHER" >&2; fail=1; fi
if [ -n "$PLAIN" ]; then echo "unprefixed references:" >&2; printf '%s\n' "$PLAIN" >&2; fail=1; fi
[ "$fail" -eq 0 ] && echo "VECTOR ENGINE OK" || { echo "VECTOR ENGINE CHECK FAILED" >&2; exit 1; }
