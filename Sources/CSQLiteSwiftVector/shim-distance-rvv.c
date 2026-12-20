// SPDX-License-Identifier: Apache-2.0
// Compiles vendor/sqlite-vector/distance-rvv.c unchanged (SQLiteVector trait only).
#if defined(SQLITESWIFT_VECTOR)
#include "vector_prefix.h"
#include "vendor/sqlite-vector/distance-rvv.c"
#else
typedef int csqliteswift_vector_disabled;
#endif
