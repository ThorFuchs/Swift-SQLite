// SPDX-License-Identifier: Apache-2.0
//
// Included first by every SQLite-Vector shim: the engine's prefix map, so the
// extension calls sqliteswift_sqlite3_*; the extension's own prefix map, so none of
// its external symbols can collide with another copy; and SQLITE_CORE (static
// registration, no API routine table).
#include "../CSQLiteSwiftIsolated/isolated_prefix.h"
#include "vector_symbols.h"
#ifndef SQLITE_CORE
#define SQLITE_CORE 1
#endif
