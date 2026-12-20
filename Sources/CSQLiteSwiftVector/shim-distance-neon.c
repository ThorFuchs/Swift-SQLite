// SPDX-License-Identifier: Apache-2.0
// Compiles vendor/sqlite-vector/distance-neon.c unchanged (SQLiteVector trait only).
#if defined(SQLITESWIFT_VECTOR)
#include "vector_prefix.h"
#include "vendor/sqlite-vector/distance-neon.c"
#else
typedef int csqliteswift_vector_disabled;
#endif
