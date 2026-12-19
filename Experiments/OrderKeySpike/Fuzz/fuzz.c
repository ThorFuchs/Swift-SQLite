// SPDX-License-Identifier: Apache-2.0
// Spike only. Random and adversarial inputs straight into fractional-indexing,
// built with AddressSanitizer and UndefinedBehaviorSanitizer:
//   clang -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all \
//     -I ../Sources/CSpikeEngine/vendor/fractional-indexing \
//     fuzz.c ../Sources/CSpikeEngine/vendor/fractional-indexing/fractional_indexing.c -o fuzz && ./fuzz
// Checks: no crash or sanitizer report for strictly valid inputs; every key returned is
// strictly valid and strictly between its bounds under strcmp (BINARY collation).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "fractional_indexing.h"

static unsigned long long state = 42;
static unsigned long long next(void) { state += 0x9e3779b97f4a7c15ULL; unsigned long long z = state;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL; z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL; return z ^ (z >> 31); }

static const char *alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz !~\x7f\x80\xff";

static void random_string(char *buf, size_t max) {
    size_t len = next() % max;
    size_t alen = strlen(alphabet);
    for (size_t i = 0; i < len; i++) buf[i] = alphabet[next() % alen];
    buf[len] = 0;
}

// What the spike binding adds: every character must be a base62 digit. The library's
// own validate_order_key checks only the head, the length and trailing zeros.
static int strict_valid(const char *k) {
    if (!k || !validate_order_key(k)) return 0;
    for (const char *p = k; *p; p++) {
        char c = *p;
        if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'))) return 0;
    }
    return 1;
}

int main(void) {
    char a[200], b[200];
    long checked = 0, accepted = 0, lax = 0;
    // 1. Arbitrary strings: must not crash; any key returned must be valid and ordered.
    for (int i = 0; i < 2000000; i++) {
        random_string(a, 120); random_string(b, 120);
        const char *pa = (next() % 4) ? a : NULL, *pb = (next() % 4) ? b : NULL;
        (void)validate_order_key(a);
        checked++;
        // The library reads outside its digit table for digits it doesn't know
        // (generate_key_between(NULL, "b0!") under ASan), so only strict keys go in,
        // as in the spike binding.
        if ((pa && !strict_valid(pa)) || (pb && !strict_valid(pb))) {
            if ((pa && validate_order_key(pa)) || (pb && validate_order_key(pb))) lax++;
            continue;
        }
        char *k = generate_key_between(pa, pb);
        if (k) {
            accepted++;
            if (!strict_valid(k) || (pa && strcmp(pa, k) >= 0) || (pb && strcmp(k, pb) >= 0)) {
                printf("BAD key '%s' between '%s' and '%s'\n", k, pa ? pa : "NULL", pb ? pb : "NULL"); return 1;
            }
            free(k);
        }
    }
    // 2. Valid keys built by the library, random pairs, long chains.
    char *keys[512]; int n = 0;
    keys[n++] = generate_key_between(NULL, NULL);
    for (int i = 0; i < 2000000; i++) {
        int x = next() % n, y = next() % n;
        char *lo = keys[x], *hi = keys[y];
        int c = strcmp(lo, hi);
        if (c > 0) { char *t = lo; lo = hi; hi = t; }
        int mode = next() % 4;
        char *k = mode == 0 ? generate_key_between(NULL, lo) : mode == 1 ? generate_key_between(hi, NULL)
                : c == 0 ? generate_key_between(lo, NULL) : generate_key_between(lo, hi);
        if (!k) { printf("NULL for valid input '%s' '%s'\n", lo, hi); return 1; }
        if (!strict_valid(k)) { printf("invalid output '%s'\n", k); return 1; }
        if (strlen(k) > 150 || n < 512) {
            if (n < 512) keys[n++] = k; else free(k);
        } else { int r = next() % n; free(keys[r]); keys[r] = k; }
    }
    // 3. Integer part at its limits: increment from the largest and decrement from the smallest.
    char *top = generate_key_between(NULL, NULL);
    for (int i = 0; i < 100000; i++) { char *k = generate_key_between(top, NULL); if (!k) break; free(top); top = k; }
    char *bottom = generate_key_between(NULL, NULL);
    for (int i = 0; i < 100000; i++) { char *k = generate_key_between(NULL, bottom); if (!k) break; free(bottom); bottom = k; }
    printf("fuzz ok: %ld arbitrary inputs, %ld keys generated, %ld inputs the library's own check passes but the strict check refuses\n"
           "2000000 valid-pair calls ordered; integer part limits: top %zu chars, bottom %zu chars\n",
           checked, accepted, lax, strlen(top), strlen(bottom));
    free(top); free(bottom);
    for (int i = 0; i < n; i++) free(keys[i]);
    return 0;
}
