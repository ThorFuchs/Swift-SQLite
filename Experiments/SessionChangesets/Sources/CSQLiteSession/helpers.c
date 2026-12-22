// SPDX-License-Identifier: Apache-2.0
#include "csqlitesession.h"

// sqlite3_config is variadic, so Swift can't call it. Turn on memory statistics
// before SQLite initializes, to measure apply and capture memory.
int csession_enable_memstatus(void) {
    return sqlite3_config(SQLITE_CONFIG_MEMSTATUS, 1);
}
