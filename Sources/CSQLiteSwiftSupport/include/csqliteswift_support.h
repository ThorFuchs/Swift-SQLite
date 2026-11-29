// SPDX-License-Identifier: Apache-2.0
//
// Wrappers for SQLite's variadic C functions, which Swift can't call directly.
// Original to this package; the vendored amalgamation is not touched. Built on
// every platform: on Apple platforms it calls the system SQLite, on Linux the
// vendored engine compiled by CSQLiteSwift.
#ifndef CSQLITESWIFT_SUPPORT_H
#define CSQLITESWIFT_SUPPORT_H

/// Calls `sqlite3_db_config(db, op, value, &current)` for an integer option such as
/// `SQLITE_DBCONFIG_DEFENSIVE`. A negative `value` leaves the option unchanged and
/// only reads it. Returns the SQLite result code; `current` receives the value in
/// force afterwards.
int csqliteswift_db_config_int(void *db, int op, int value, int *current);

#endif
