#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Verifies that the vendored SQLite amalgamation is byte-identical to the pinned
# upstream release (see Sources/CSQLiteSwift/PROVENANCE.md).
set -eu
cd "$(dirname "$0")/.."
if command -v sha256sum >/dev/null 2>&1; then
  SHA="sha256sum"
else
  SHA="shasum -a 256"
fi
check() {
  actual=$($SHA "$2" | cut -d' ' -f1)
  if [ "$actual" != "$1" ]; then
    echo "MISMATCH $2: expected $1, got $actual" >&2
    exit 1
  fi
  echo "OK $2 $actual"
}
check d16663a4682aed21b2e595c68d94758b94c1efba655636093cf18f12b4c1df5a Sources/CSQLiteSwift/sqlite3.c
check 40f64c4288bb9ec835d5f8926bfcbb610e715af625d4041a4d82beaaa3945ed6 Sources/CSQLiteSwift/include/sqlite3.h
