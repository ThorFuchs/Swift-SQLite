// SPDX-License-Identifier: Apache-2.0
//
// The repository's db_config wrapper, unchanged, compiled with the prefix map so its
// own sqlite3_db_config prototype binds to the isolated engine, not to whichever
// sqlite3 the linker finds first.
#include "../CSQLiteSwift/private/isolated_prefix.h"
#include "../../../../Sources/CSQLiteSwiftSupport/support.c"
