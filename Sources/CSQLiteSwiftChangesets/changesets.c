// SPDX-License-Identifier: Apache-2.0
//
// See include/csqliteswift_changesets.h. Compiled against the prefixed engine; empty
// without the SQLiteChangesets trait.
#include "csqliteswift_changesets.h"
#if defined(SQLITESWIFT_CHANGESETS)
#include "../CSQLiteSwiftIsolated/isolated_prefix.h"
#include "sqlite3.h"

_Static_assert(CSQLITESWIFT_CONFLICT_DATA == SQLITE_CHANGESET_DATA, "conflict kinds");
_Static_assert(CSQLITESWIFT_CONFLICT_NOTFOUND == SQLITE_CHANGESET_NOTFOUND, "conflict kinds");
_Static_assert(CSQLITESWIFT_CONFLICT_CONFLICT == SQLITE_CHANGESET_CONFLICT, "conflict kinds");
_Static_assert(CSQLITESWIFT_CONFLICT_CONSTRAINT == SQLITE_CHANGESET_CONSTRAINT, "conflict kinds");
_Static_assert(CSQLITESWIFT_CONFLICT_FOREIGN_KEY == SQLITE_CHANGESET_FOREIGN_KEY, "conflict kinds");
_Static_assert(CSQLITESWIFT_RESOLVE_OMIT == SQLITE_CHANGESET_OMIT, "resolutions");
_Static_assert(CSQLITESWIFT_RESOLVE_REPLACE == SQLITE_CHANGESET_REPLACE, "resolutions");
_Static_assert(CSQLITESWIFT_RESOLVE_ABORT == SQLITE_CHANGESET_ABORT, "resolutions");

int csqliteswift_session_create(void *db, void **session) {
    return sqlite3session_create((sqlite3 *)db, "main", (sqlite3_session **)session);
}
int csqliteswift_session_attach(void *session, const char *table) {
    return sqlite3session_attach((sqlite3_session *)session, table);
}
int csqliteswift_session_changeset(void *session, int *size, void **bytes) {
    return sqlite3session_changeset((sqlite3_session *)session, size, bytes);
}
void csqliteswift_session_delete(void *session) { sqlite3session_delete((sqlite3_session *)session); }
void csqliteswift_changesets_free(void *bytes) { sqlite3_free(bytes); }

// SQLite takes the bytes as void * but only reads them.
int csqliteswift_changeset_start(void **iterator, int size, const void *bytes) {
    return sqlite3changeset_start((sqlite3_changeset_iter **)iterator, size, (void *)bytes);
}
int csqliteswift_changeset_next(void *iterator) {
    return sqlite3changeset_next((sqlite3_changeset_iter *)iterator);
}
int csqliteswift_changeset_finalize(void *iterator) {
    return sqlite3changeset_finalize((sqlite3_changeset_iter *)iterator);
}
int csqliteswift_changeset_op(void *iterator, const char **table, int *columns, int *operation) {
    return sqlite3changeset_op((sqlite3_changeset_iter *)iterator, table, columns, operation, 0);
}
int csqliteswift_changeset_pk(void *iterator, const unsigned char **flags, int *columns) {
    return sqlite3changeset_pk((sqlite3_changeset_iter *)iterator, (unsigned char **)flags, columns);
}
int csqliteswift_changeset_old(void *iterator, int column, void **value) {
    return sqlite3changeset_old((sqlite3_changeset_iter *)iterator, column, (sqlite3_value **)value);
}
int csqliteswift_changeset_new(void *iterator, int column, void **value) {
    return sqlite3changeset_new((sqlite3_changeset_iter *)iterator, column, (sqlite3_value **)value);
}
int csqliteswift_changeset_conflict(void *iterator, int column, void **value) {
    return sqlite3changeset_conflict((sqlite3_changeset_iter *)iterator, column, (sqlite3_value **)value);
}
int csqliteswift_changeset_fk_conflicts(void *iterator, int *count) {
    return sqlite3changeset_fk_conflicts((sqlite3_changeset_iter *)iterator, count);
}

struct handler {
    int (*conflict)(void *context, int kind, void *iterator);
    void *context;
};
static int on_conflict(void *context, int kind, sqlite3_changeset_iter *iterator) {
    struct handler *handler = context;
    return handler->conflict(handler->context, kind, iterator);
}
int csqliteswift_changeset_apply(void *db, int size, const void *bytes,
                                 int (*conflict)(void *context, int kind, void *iterator), void *context) {
    struct handler handler = {conflict, context};
    return sqlite3changeset_apply_v2((sqlite3 *)db, size, (void *)bytes, 0, on_conflict, &handler, 0, 0,
                                     SQLITE_CHANGESETAPPLY_FKNOACTION);
}
#else
typedef int csqliteswift_changesets_unused;
#endif
