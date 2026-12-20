// SPDX-License-Identifier: Apache-2.0
// Compiles vendor/sqlite-vector/distance-avx2.c unchanged (SQLiteVector trait only).
#if defined(SQLITESWIFT_VECTOR)
#include "vector_prefix.h"
#include "vendor/sqlite-vector/distance-avx2.c"
#else
typedef int csqliteswift_vector_disabled;
#endif
