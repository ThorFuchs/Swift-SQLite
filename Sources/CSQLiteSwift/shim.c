// SPDX-License-Identifier: Apache-2.0
//
// Compiles the pinned, unmodified SQLite amalgamation (sqlite3.c, excluded from the
// target's own source list) on Linux only. Apple platforms use the system SQLite,
// so this translation unit is intentionally empty there. With the IsolatedEngine
// trait, CSQLiteSwiftIsolated compiles a prefixed copy instead, so no unprefixed
// SQLite symbol is defined.

#if defined(__linux__) && !defined(SQLITESWIFT_ISOLATED_ENGINE)
#include "sqlite3.c"
#else
typedef int csqliteswift_unused_on_this_platform;
#endif
