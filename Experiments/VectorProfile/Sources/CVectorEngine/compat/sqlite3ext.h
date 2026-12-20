// SPDX-License-Identifier: Apache-2.0
//
// Stands in for SQLite's sqlite3ext.h. SQLite-Vector is compiled with SQLITE_CORE,
// so it calls the engine directly and needs only the core declarations; no API
// routine table and no loadable-extension entry points exist in this build.
#ifndef VECTOR_PROFILE_SQLITE3EXT_H
#define VECTOR_PROFILE_SQLITE3EXT_H
#include "../headers/sqlite3.h"
typedef struct sqlite3_api_routines sqlite3_api_routines;
#define SQLITE_EXTENSION_INIT1
#define SQLITE_EXTENSION_INIT2(v) (void)(v)
#endif
