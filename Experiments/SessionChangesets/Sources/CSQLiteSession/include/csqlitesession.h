// SPDX-License-Identifier: Apache-2.0
// The session API is declared only when both flags are set, also for importers.
#ifndef CSQLITESESSION_H
#define CSQLITESESSION_H
#ifndef SQLITE_ENABLE_SESSION
#define SQLITE_ENABLE_SESSION 1
#endif
#ifndef SQLITE_ENABLE_PREUPDATE_HOOK
#define SQLITE_ENABLE_PREUPDATE_HOOK 1
#endif
#include "../../../../../Sources/CSQLiteSwift/include/sqlite3.h"
int csession_enable_memstatus(void);
#endif
