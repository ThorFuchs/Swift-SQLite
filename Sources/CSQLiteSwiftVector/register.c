// SPDX-License-Identifier: Apache-2.0
//
// The only entry points Swift sees: registration on one connection and the
// vendored version. Swift never sees SQLite's declarations through this module.
#include "csqliteswift_vector.h"
#if defined(SQLITESWIFT_VECTOR)
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include "vector_prefix.h"
#include "sqlite3.h"
#include "vendor/sqlite-vector/sqlite-vector.h"

// The vendored kernel selection (prefixed by vector_symbols.h).
void init_distance_functions(bool force_cpu);
void csqliteswift_vector_init_distance_functions_once(bool force_cpu);

static pthread_once_t kernels_once = PTHREAD_ONCE_INIT;
static void select_kernels(void) { init_distance_functions(false); }

// Replaces SQLite-Vector's per-registration call (see shim-sqlite-vector.c): the
// tables are filled once, and pthread_once orders that before every later use.
void csqliteswift_vector_init_distance_functions_once(bool force_cpu) {
    (void)force_cpu;  // SQLite-Vector always passes false
    pthread_once(&kernels_once, select_kernels);
}

// sqlite3_vector_init also stores a shared mutex pointer in a static; registering
// one connection at a time keeps those stores from racing each other.
static pthread_mutex_t registration = PTHREAD_MUTEX_INITIALIZER;

int csqliteswift_vector_register(void *db, char **message) {
    pthread_mutex_lock(&registration);
    int rc = sqlite3_vector_init((sqlite3 *)db, message, NULL);
    pthread_mutex_unlock(&registration);
    return rc;
}

void csqliteswift_vector_free(char *message) { sqlite3_free(message); }

const char *csqliteswift_vector_version(void) { return SQLITE_VECTOR_VERSION; }
#else
int csqliteswift_vector_register(void *db, char **message) { (void)db; (void)message; return 1; }
void csqliteswift_vector_free(char *message) { (void)message; }
const char *csqliteswift_vector_version(void) { return ""; }
#endif
