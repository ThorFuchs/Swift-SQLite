// SPDX-License-Identifier: Apache-2.0
//
// See include/csqliteswift_support.h. The prototype below is SQLite's public one,
// declared here so this file needs no SQLite header and links against whichever
// engine the platform uses.
#include "csqliteswift_support.h"

#if defined(SQLITESWIFT_ISOLATED_ENGINE)
// IsolatedEngine trait: call the prefixed engine (see Scripts/generate-isolated-prefix.sh).
#define sqlite3_db_config sqliteswift_sqlite3_db_config
#endif

typedef struct sqlite3 sqlite3;
int sqlite3_db_config(sqlite3 *db, int op, ...);

int csqliteswift_db_config_int(void *db, int op, int value, int *current) {
    return sqlite3_db_config((sqlite3 *)db, op, value, current);
}
