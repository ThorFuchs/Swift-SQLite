#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Verifies that the vendored SQLite-Vector files are byte-identical to the pinned
# upstream commit (see Sources/CSQLiteSwiftVector/PROVENANCE.md) and that nothing
# was added or removed.
set -eu
cd "$(dirname "$0")/../Sources/CSQLiteSwiftVector/vendor"
if command -v sha256sum >/dev/null 2>&1; then SHA="sha256sum"; else SHA="shasum -a 256"; fi
EXPECTED="$(sed -n '/^```sha256$/,/^```$/p' ../PROVENANCE.md | sed '1d;$d')"
ACTUAL="$(find . -type f | LC_ALL=C sort | xargs $SHA)"
if [ "$EXPECTED" != "$ACTUAL" ]; then
  echo "vendored files differ from PROVENANCE.md:" >&2
  tmp="${TMPDIR:-/tmp}"
  printf '%s\n' "$EXPECTED" > "$tmp/vector-expected.$$"; printf '%s\n' "$ACTUAL" > "$tmp/vector-actual.$$"
  diff "$tmp/vector-expected.$$" "$tmp/vector-actual.$$" >&2 || true
  rm -f "$tmp/vector-expected.$$" "$tmp/vector-actual.$$"
  exit 1
fi
echo "OK $(printf '%s\n' "$ACTUAL" | wc -l | tr -d ' ') vendored files match PROVENANCE.md"
