// SPDX-License-Identifier: Apache-2.0
// Spike only. Compiles the repository's pinned, unmodified amalgamation and adds
// sqliteai/fractional-indexing as three deterministic SQL functions. The library is
// plain C, not a SQLite extension; this file is the whole binding.
#include "sqlite3.c"
#include "spike.h"
#include "vendor/fractional-indexing/fractional_indexing.h"

// The library allocates with SQLite's allocator, so its memory shows up in
// sqlite3_memory_used and obeys sqlite3_hard_heap_limit64.
static void *fi_malloc(size_t n) { return n > 0x7fffffff ? NULL : sqlite3_malloc((int)n); }
static void *fi_calloc(size_t c, size_t n) {
    if (n != 0 && c > 0x7fffffff / n) return NULL;
    void *p = sqlite3_malloc((int)(c * n));
    if (p) memset(p, 0, c * n);
    return p;
}
static void fi_free(void *p) { sqlite3_free(p); }

// The library's validate_order_key checks the head, the length and trailing zeros,
// but not the digits, and generate_key_between reads outside its digit table for an
// unknown digit (generate_key_between(NULL, "b0!") under ASan). So every key that
// comes from SQL is checked here first: base62 digits only, at most 1024 bytes.
static int fi_strict_valid(const char *k, int n) {
    if (n <= 0 || n > 1024 || !validate_order_key(k)) return 0;
    for (int i = 0; i < n; i++) {
        char c = k[i];
        if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'))) return 0;
    }
    return 1;
}

// NULL (SQL NULL) means an open end. Anything else must be a strictly valid TEXT key.
static int fi_arg(sqlite3_context *ctx, sqlite3_value *v, const char **out) {
    if (sqlite3_value_type(v) == SQLITE_NULL) { *out = NULL; return 1; }
    if (sqlite3_value_type(v) != SQLITE_TEXT) {
        sqlite3_result_error(ctx, "order key must be TEXT or NULL", -1);
        return 0;
    }
    *out = (const char *)sqlite3_value_text(v);
    if (!*out || !fi_strict_valid(*out, sqlite3_value_bytes(v))) {
        sqlite3_result_error(ctx, "invalid order key", -1);
        return 0;
    }
    return 1;
}

// order_key_between(a, b): a key that sorts strictly between a and b (BINARY).
static void fi_between(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    (void)argc;
    const char *a, *b;
    if (!fi_arg(ctx, argv[0], &a) || !fi_arg(ctx, argv[1], &b)) return;
    char *error = NULL;
    char *key = generate_key_between_custom(a, b,
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", &error);
    if (!key) { sqlite3_result_error(ctx, error ? error : "order key failed", -1); return; }
    if (strlen(key) > 1024) {  // same cap as inputs: the gap is exhausted, rebalance
        fi_free(key);
        sqlite3_result_error(ctx, "order key too long; rebalance the list", -1);
        return;
    }
    sqlite3_result_text(ctx, key, -1, fi_free);
}

// order_keys_between(a, b, n): n ascending keys between a and b, as a JSON array.
static void fi_n_between(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    (void)argc;
    const char *a, *b;
    if (!fi_arg(ctx, argv[0], &a) || !fi_arg(ctx, argv[1], &b)) return;
    sqlite3_int64 n = sqlite3_value_int64(argv[2]);
    if (n < 1 || n > 100000) { sqlite3_result_error(ctx, "n must be 1...100000", -1); return; }
    char *error = NULL;
    char **keys = generate_n_keys_between_custom(a, b, (int)n,
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", &error);
    if (!keys) { sqlite3_result_error(ctx, error ? error : "order keys failed", -1); return; }
    sqlite3_str *json = sqlite3_str_new(sqlite3_context_db_handle(ctx));
    sqlite3_str_appendchar(json, 1, '[');
    for (int i = 0; i < n; i++) {
        // Base62 keys need no JSON escaping.
        sqlite3_str_appendf(json, i ? ",\"%s\"" : "\"%s\"", keys[i]);
    }
    sqlite3_str_appendchar(json, 1, ']');
    free_keys(keys, (int)n);
    int rc = sqlite3_str_errcode(json);
    char *text = sqlite3_str_finish(json);
    if (rc != SQLITE_OK || !text) { sqlite3_free(text); sqlite3_result_error_nomem(ctx); return; }
    sqlite3_result_text(ctx, text, -1, sqlite3_free);
    sqlite3_result_subtype(ctx, 'J');
}

// order_key_valid(k): 1 if k is a strictly valid base62 order key, else 0.
static void fi_valid(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    (void)argc;
    if (sqlite3_value_type(argv[0]) != SQLITE_TEXT) { sqlite3_result_int(ctx, 0); return; }
    const char *k = (const char *)sqlite3_value_text(argv[0]);
    sqlite3_result_int(ctx, k && fi_strict_valid(k, sqlite3_value_bytes(argv[0])));
}

static int fi_init(sqlite3 *db, char **pzErrMsg, const sqlite3_api_routines *pApi) {
    (void)pzErrMsg; (void)pApi;
    int flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS;
    int rc = sqlite3_create_function(db, "order_key_between", 2, flags, 0, fi_between, 0, 0);
    if (rc == SQLITE_OK) rc = sqlite3_create_function(db, "order_keys_between", 3, flags | SQLITE_RESULT_SUBTYPE, 0, fi_n_between, 0, 0);
    if (rc == SQLITE_OK) rc = sqlite3_create_function(db, "order_key_valid", 1, flags, 0, fi_valid, 0, 0);
    return rc;
}

int spike_register_order_keys(void) {
    int rc = sqlite3_initialize();
    if (rc != SQLITE_OK) return rc;
    static const fractional_indexing_allocator allocator = { fi_malloc, fi_calloc, fi_free };
    fractional_indexing_set_allocator(&allocator);
    return sqlite3_auto_extension((void (*)(void))fi_init);
}
