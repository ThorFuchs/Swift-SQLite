// SPDX-License-Identifier: Apache-2.0
//
// SQLite's session extension in the prefixed engine of the IsolatedEngine trait
// (SQLiteChangesets trait). sqlite3.h declares the extension only with
// SQLITE_ENABLE_SESSION, which a package trait can't pass to Swift's importer, so
// Swift calls it through these functions. Connections, sessions, iterators and
// values are untyped pointers here. Every int result is an SQLite result code.
#ifndef CSQLITESWIFT_CHANGESETS_H
#define CSQLITESWIFT_CHANGESETS_H

/// Starts recording changes to the main schema of the connection `db` (a sqlite3*).
int csqliteswift_session_create(void *db, void **session);
int csqliteswift_session_attach(void *session, const char *table);
/// Writes the changes so far to `*bytes`; release them with csqliteswift_changesets_free.
int csqliteswift_session_changeset(void *session, int *size, void **bytes);
void csqliteswift_session_delete(void *session);
void csqliteswift_changesets_free(void *bytes);

/// Iterates over a changeset. `bytes` must stay valid until the iterator is finalized.
int csqliteswift_changeset_start(void **iterator, int size, const void *bytes);
int csqliteswift_changeset_next(void *iterator);
int csqliteswift_changeset_finalize(void *iterator);
int csqliteswift_changeset_op(void *iterator, const char **table, int *columns, int *operation);
/// One byte per column, nonzero for primary-key columns.
int csqliteswift_changeset_pk(void *iterator, const unsigned char **flags, int *columns);
/// Each sets `*value` to a sqlite3_value*, or to NULL if the change doesn't carry one.
int csqliteswift_changeset_old(void *iterator, int column, void **value);
int csqliteswift_changeset_new(void *iterator, int column, void **value);
int csqliteswift_changeset_conflict(void *iterator, int column, void **value);
int csqliteswift_changeset_fk_conflicts(void *iterator, int *count);

/// Applies a changeset without running foreign-key actions, because the changeset
/// already carries their effects. `conflict` receives a CSQLITESWIFT_CONFLICT_* kind and
/// returns a CSQLITESWIFT_RESOLVE_* answer; changesets.c checks both against SQLite's values.
#define CSQLITESWIFT_CONFLICT_DATA 1
#define CSQLITESWIFT_CONFLICT_NOTFOUND 2
#define CSQLITESWIFT_CONFLICT_CONFLICT 3
#define CSQLITESWIFT_CONFLICT_CONSTRAINT 4
#define CSQLITESWIFT_CONFLICT_FOREIGN_KEY 5
#define CSQLITESWIFT_RESOLVE_OMIT 0
#define CSQLITESWIFT_RESOLVE_REPLACE 1
#define CSQLITESWIFT_RESOLVE_ABORT 2
int csqliteswift_changeset_apply(void *db, int size, const void *bytes,
                                 int (*conflict)(void *context, int kind, void *iterator), void *context);

#endif
