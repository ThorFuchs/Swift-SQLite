// SPDX-License-Identifier: Apache-2.0
//
// The module SQLiteSwift imports as CSQLiteSwift. The redefine_extname pragmas come
// first, so every declaration in the unchanged sqlite3.h binds to the prefixed
// symbol while Swift keeps calling sqlite3_open_v2 and friends.
#include "isolated_extname.h"
#include "../../../../../Sources/CSQLiteSwift/include/sqlite3.h"
#include "csqliteswift_thread.h"
