// SPDX-License-Identifier: Apache-2.0
//
// SQLite-Vector, statically compiled into the prefixed engine of the IsolatedEngine
// trait (SQLiteVector trait). Registration is explicit, one connection at a time.
#ifndef CSQLITESWIFT_VECTOR_H
#define CSQLITESWIFT_VECTOR_H

/// Registers SQLite-Vector on the connection `db` (a sqlite3*). Returns an SQLite
/// result code; on failure `*message` may hold a message to release with
/// csqliteswift_vector_free.
int csqliteswift_vector_register(void *db, char **message);

/// Releases a message returned by csqliteswift_vector_register.
void csqliteswift_vector_free(char *message);

/// The vendored SQLite-Vector version, for example "1.2.0".
const char *csqliteswift_vector_version(void);

#endif
