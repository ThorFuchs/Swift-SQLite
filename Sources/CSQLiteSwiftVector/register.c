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

// Connections register one at a time, so sqlite3_vector_init never overlaps itself.
static pthread_mutex_t registration = PTHREAD_MUTEX_INITIALIZER;

// SQLite-Vector's quantized index can return wrong results without an error (stale
// rows, old scales on open connections; Documentation/VectorSearch.md). Its entry
// points are replaced on every connection by ones that only fail.
#define QUANTIZED_REFUSED "quantized vector search is not supported, use vector_full_scan"

static void refuse_function(sqlite3_context *context, int count, sqlite3_value **values) {
    (void)count; (void)values;
    sqlite3_result_error(context, QUANTIZED_REFUSED, -1);
}

static int refuse_table(sqlite3 *db, void *aux, int argc, const char *const *argv, sqlite3_vtab **table, char **message) {
    (void)db; (void)aux; (void)argc; (void)argv; (void)table;
    *message = sqlite3_mprintf("%s", QUANTIZED_REFUSED);
    return SQLITE_ERROR;
}

// No xCreate, like the modules it replaces: usable only as a table-valued function.
static const sqlite3_module refused_module = { .iVersion = 0, .xConnect = refuse_table };

static int refuse_quantized(sqlite3 *db) {
    static const struct { const char *name; int arguments; } functions[] = {
        {"vector_quantize", 2}, {"vector_quantize", 3}, {"vector_quantize_memory", 2},
        {"vector_quantize_preload", 2}, {"vector_quantize_cleanup", 2},
    };
    static const char *const modules[] = {"vector_quantize_scan", "vector_quantize_scan_stream"};
    int rc = SQLITE_OK;
    for (size_t i = 0; rc == SQLITE_OK && i < sizeof functions / sizeof *functions; i++)
        rc = sqlite3_create_function(db, functions[i].name, functions[i].arguments, SQLITE_UTF8, NULL,
                                     refuse_function, NULL, NULL);
    for (size_t i = 0; rc == SQLITE_OK && i < sizeof modules / sizeof *modules; i++)
        rc = sqlite3_create_module(db, modules[i], &refused_module, NULL);
    return rc;
}

int csqliteswift_vector_register(void *db, char **message) {
    pthread_mutex_lock(&registration);
    int rc = sqlite3_vector_init((sqlite3 *)db, message, NULL);
    pthread_mutex_unlock(&registration);
    return rc == SQLITE_OK ? refuse_quantized((sqlite3 *)db) : rc;
}

void csqliteswift_vector_free(char *message) { sqlite3_free(message); }

const char *csqliteswift_vector_version(void) { return SQLITE_VECTOR_VERSION; }
#else
int csqliteswift_vector_register(void *db, char **message) { (void)db; (void)message; return 1; }
void csqliteswift_vector_free(char *message) { (void)message; }
const char *csqliteswift_vector_version(void) { return ""; }
#endif
