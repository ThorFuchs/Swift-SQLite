// SPDX-License-Identifier: Apache-2.0
// Compiles vendor/sqlite-vector/sqlite-vector.c unchanged (SQLiteVector trait only).
//
// sqlite3_vector_init calls init_distance_functions on every registration, and that
// rewrites the process-wide kernel tables while other connections may be reading
// them. The call is routed to a wrapper in register.c that runs it exactly once.
#if defined(SQLITESWIFT_VECTOR)
#include "vector_prefix.h"
#undef init_distance_functions
#define init_distance_functions csqliteswift_vector_init_distance_functions_once
#include "vendor/sqlite-vector/sqlite-vector.c"
#else
typedef int csqliteswift_vector_disabled;
#endif
