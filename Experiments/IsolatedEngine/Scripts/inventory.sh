#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Symbol inventory for the isolated engine (ELF; Linux). Builds the coexistence
# probe and checks, with nm:
#   1. the engine object defines only prefixed SQLite symbols;
#   2. the db_config wrapper and every SQLiteSwift object reference only prefixed ones;
#   3. the final binary defines no unprefixed sqlite3 symbol; its unprefixed
#      references are undefined and resolved by the platform's libsqlite3.
# Usage: Scripts/inventory.sh [debug|release]
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product Coexistence >/dev/null
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Coexistence"
OBJ_ROOT=".build"
fail=0
defined() { nm -g --defined-only "$1" | awk 'NF == 3 { print $3 }'; }
undefined() { nm -g --undefined-only "$1" | awk '{ print $NF }'; }

ENGINE=$(find "$OBJ_ROOT" -ipath "*$CONFIG*" -name 'shim*.o' | grep -i csqliteswift | grep -v support | head -1)
SUPPORT=$(find "$OBJ_ROOT" -ipath "*$CONFIG*" -name 'support_shim*.o' | head -1)
SWIFT_OBJS=$(find "$OBJ_ROOT" -ipath "*$CONFIG*" -path "*/SQLiteSwift-*.build/*" -name '*.o' | grep -v Testing)

prefixed=$(defined "$ENGINE" | grep -c '^sqliteswift_sqlite3' || true)
plain=$(defined "$ENGINE" | grep -c '^sqlite3' || true)
echo "engine object: $prefixed prefixed definitions, $plain unprefixed"
[ "$plain" -eq 0 ] && [ "$prefixed" -gt 0 ] || fail=1

support_plain=$(undefined "$SUPPORT" | grep -c '^sqlite3' || true)
support_prefixed=$(undefined "$SUPPORT" | grep -c '^sqliteswift_sqlite3' || true)
echo "db_config wrapper: references $support_prefixed prefixed, $support_plain unprefixed"
[ "$support_plain" -eq 0 ] && [ "$support_prefixed" -eq 1 ] || fail=1

swift_plain=0; swift_prefixed=0
for o in $SWIFT_OBJS; do
  swift_plain=$((swift_plain + $(undefined "$o" | grep -c '^sqlite3' || true)))
  swift_prefixed=$((swift_prefixed + $(undefined "$o" | grep -c '^sqliteswift_sqlite3' || true)))
done
echo "SQLiteSwift objects: $swift_prefixed prefixed references, $swift_plain unprefixed"
[ "$swift_plain" -eq 0 ] && [ "$swift_prefixed" -gt 0 ] || fail=1

bin_plain_defined=$(defined "$BIN" | grep -c '^sqlite3' || true)
bin_prefixed=$(defined "$BIN" | grep -c '^sqliteswift_sqlite3' || true)
bin_plain_undefined=$(undefined "$BIN" | grep -c '^sqlite3' || true)
echo "binary: $bin_prefixed prefixed definitions, $bin_plain_defined unprefixed definitions, $bin_plain_undefined unprefixed references (system libsqlite3)"
[ "$bin_plain_defined" -eq 0 ] || fail=1
if command -v ldd >/dev/null; then ldd "$BIN" | grep -o 'libsqlite3[^ ]*' | sed 's/^/binary links: /'; fi
echo "binary size: $(wc -c < "$BIN" | tr -d ' ') bytes ($CONFIG)"
[ "$fail" -eq 0 ] && echo "INVENTORY OK" || { echo "INVENTORY FAILED" >&2; exit 1; }
