// SPDX-License-Identifier: Apache-2.0
// Spike only. Compiles the repository's pinned, unmodified amalgamation (also on
// Apple platforms, which is what "one pinned engine everywhere" means) and registers
// the two vector extensions statically, without loadable-extension support.
#include "sqlite3.c"
#include "spike.h"

int sqlite3_vec_init(sqlite3 *db, char **pzErrMsg, const sqlite3_api_routines *pApi);
int sqlite3_vector_init(sqlite3 *db, char **pzErrMsg, const sqlite3_api_routines *pApi);
const char *spike_vec_version_string(void);

int spike_register_extensions(void) {
    int rc = sqlite3_initialize();
    if (rc != SQLITE_OK) return rc;
    rc = sqlite3_auto_extension((void (*)(void))sqlite3_vec_init);
    if (rc != SQLITE_OK) return rc;
    return sqlite3_auto_extension((void (*)(void))sqlite3_vector_init);
}

const char *spike_sqlite_vec_version(void) { return spike_vec_version_string(); }
#include "vendor/sqlite-vector/sqlite-vector.h"
const char *spike_sqlite_vector_version(void) { return SQLITE_VECTOR_VERSION; }
