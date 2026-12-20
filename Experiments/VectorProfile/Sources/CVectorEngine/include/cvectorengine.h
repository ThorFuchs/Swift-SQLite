// SPDX-License-Identifier: Apache-2.0
//
// Swift's view of the prefixed engine and of SQLite-Vector's entry point. The
// extname pragmas come first; the headers are reached through ../headers so that
// no other module claims them.
#include "../../../../../Sources/CSQLiteSwiftIsolated/include/isolated_extname.h"
#include "../headers/sqlite3.h"
#if defined(__APPLE__)
#pragma redefine_extname sqlite3_vector_init _sqliteswift_sqlite3_vector_init
#else
#pragma redefine_extname sqlite3_vector_init sqliteswift_sqlite3_vector_init
#endif
/// SQLite-Vector 1.2.0's initializer, registered explicitly on one connection.
int sqlite3_vector_init(sqlite3 *db, char **pzErrMsg, const void *pApi);
/// The SQLite-Vector version this build vendors.
const char *vector_profile_vector_version(void);
