// SPDX-License-Identifier: Apache-2.0
// Spike only: one pinned SQLite engine with sqlite-vec and SQLite-Vector compiled in.
#ifndef SPIKE_H
#define SPIKE_H
#include "sqlite3.h"

/// Registers sqlite-vec and SQLite-Vector for every connection opened afterwards.
int spike_register_extensions(void);
/// The versions compiled in, for the report.
const char *spike_sqlite_vec_version(void);
const char *spike_sqlite_vector_version(void);
/// A Swift-free cosine distance baseline, for comparison with a Swift function.
#endif
