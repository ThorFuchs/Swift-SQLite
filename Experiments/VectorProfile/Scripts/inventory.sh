#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Lists the external symbols of the statically compiled SQLite-Vector objects that
# carry no sqliteswift_ prefix (ELF and Mach-O). Any of them would collide with a
# second static copy of SQLite-Vector in the same link. Usage: Scripts/inventory.sh
set -eu
cd "$(dirname "$0")/.."
swift build -c release >/dev/null
OBJECTS=$(find .build -ipath '*release*' -name 'shim-*.o' | grep CVectorEngine)
if [ "$(uname)" = Darwin ]; then strip_c() { sed -n 's/^_//p'; }; else strip_c() { cat; }; fi
ALL=$(for o in $OBJECTS; do nm -g --defined-only "$o" | awk 'NF == 3 { print $3 }' | strip_c; done | LC_ALL=C sort -u)
PREFIXED=$(printf '%s\n' "$ALL" | grep -c '^sqliteswift_' || true)
PLAIN=$(printf '%s\n' "$ALL" | grep -v '^sqliteswift_' || true)
echo "SQLite-Vector objects: $PREFIXED prefixed, $(printf '%s\n' "$PLAIN" | grep -c . || true) unprefixed external symbols"
printf '%s\n' "$PLAIN" | grep -q '^sqlite3' && { echo "unprefixed sqlite3 symbol defined" >&2; exit 1; }
printf '%s\n' "$PLAIN" | sed 's/^/  /'
