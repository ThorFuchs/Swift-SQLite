// SPDX-License-Identifier: Apache-2.0
#ifndef ORDER_KEY_SPIKE_H
#define ORDER_KEY_SPIKE_H
#include "sqlite3.h"
/// Registers the order-key functions on every new connection (auto extension).
int spike_register_order_keys(void);
#endif
