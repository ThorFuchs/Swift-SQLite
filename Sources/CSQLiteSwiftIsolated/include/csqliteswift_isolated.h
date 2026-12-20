// SPDX-License-Identifier: Apache-2.0
//
// The engine module SQLiteSwift imports when the IsolatedEngine trait is enabled.
// The redefine_extname pragmas come first, so every declaration in the unchanged
// sqlite3.h binds to the prefixed symbol while Swift keeps SQLite's names.
//
// The headers are reached through the symlinks in ../vendor rather than through
// Sources/CSQLiteSwift/include: Clang would otherwise attribute them to the
// CSQLiteSwift module and import its unrenamed declarations. For the same reason,
// no SQLiteSwift source imports CSQLiteSwift while this trait is enabled.
#include "isolated_extname.h"
#include "../vendor/sqlite3.h"
#include "../vendor/csqliteswift_thread.h"
