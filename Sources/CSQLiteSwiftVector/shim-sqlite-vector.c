// SPDX-License-Identifier: Apache-2.0
// Compiles vendor/sqlite-vector/sqlite-vector.c unchanged (SQLiteVector trait only).
//
// sqlite3_vector_init calls init_distance_functions on every registration, and that
// rewrites the process-wide kernel tables while other connections may be reading
// them. The call is routed to a wrapper in register.c that runs it exactly once.
//
// It also stores the pointer to SQLite's static APP1 mutex in the global `qmutex` on
// every registration, unsynchronized with connections that read it. The macro turns that
// global into a per-thread copy of the same pointer: one mutex, no shared write.
#if defined(SQLITESWIFT_VECTOR)
#include "vector_prefix.h"
#undef init_distance_functions
#define init_distance_functions csqliteswift_vector_init_distance_functions_once
#define qmutex (*csqliteswift_vector_qmutex())
#include "vendor/sqlite-vector/sqlite-vector.c"

// Declared by the vendored `static sqlite3_mutex *qmutex;`.
static sqlite3_mutex **csqliteswift_vector_qmutex() {
    static _Thread_local sqlite3_mutex *mutex;
    if (!mutex) mutex = sqlite3_mutex_alloc(SQLITE_MUTEX_STATIC_APP1);
    return &mutex;
}
#else
typedef int csqliteswift_vector_disabled;
#endif
