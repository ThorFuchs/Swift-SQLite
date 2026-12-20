// SPDX-License-Identifier: Apache-2.0
//
// Included first by every SQLite-Vector shim: the engine prefix map (so the
// extension calls sqliteswift_sqlite3_*), SQLITE_CORE (static, no API table), and a
// prefixed name for the extension's own entry point.
#include "../../../../Sources/CSQLiteSwiftIsolated/isolated_prefix.h"
#ifndef SQLITE_CORE
#define SQLITE_CORE 1
#endif
#define sqlite3_vector_init sqliteswift_sqlite3_vector_init
