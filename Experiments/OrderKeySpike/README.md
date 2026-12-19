# Spike: fractional-indexing in the pinned engine

Architecture spike, not part of the library and not for `main`. It answers one
question: can [sqliteai/fractional-indexing](https://github.com/sqliteai/fractional-indexing)
become a fixed part of our pinned SQLite engine, as SQL functions, the same way as
SQLite-Vector?

## What is built

- The repository's pinned, unmodified amalgamation (`Sources/CSQLiteSwift/sqlite3.c`,
  SQLite 3.54.1) compiled into `CSpikeEngine`, with loadable extensions off.
- The library is plain C (one `.c`, one `.h`, no dependencies), not a SQLite
  extension. `Sources/CSpikeEngine/engine.c` is the whole binding (about 100 lines),
  registered with `sqlite3_auto_extension`:
  - `order_key_between(a, b)`: a key strictly between `a` and `b`; `NULL` is an open end.
  - `order_keys_between(a, b, n)`: `n` ascending keys as a JSON array (for `json_each`).
  - `order_key_valid(k)`: 1 or 0, usable in a `CHECK` constraint.
  All three are `DETERMINISTIC` and `INNOCUOUS`. The library allocates through
  `sqlite3_malloc`, so its memory counts against SQLite's heap limit.
- `Sources/OrderKeySpike/main.swift` checks ordering against a model in Swift and
  measures key growth and call cost. `Fuzz/fuzz.c` fuzzes the library directly
  under AddressSanitizer and UndefinedBehaviorSanitizer.

## Provenance

| Component | Version | License |
| --- | --- | --- |
| fractional-indexing | commit `78f3a825bd15dc4caff7520a876a3db01a99df5f` (2026-10-20) | Apache-2.0 (`vendor/fractional-indexing/LICENSE`) |
| SQLite | the repository's pinned amalgamation | public domain |

## Results (Linux x86_64, Swift 6.4.2, 2026-12-19)

All checks pass in release and under AddressSanitizer (`Results/linux-x86_64.json`).

| Pattern | Result |
| --- | --- |
| Append 10,000 / prepend 10,000 | order correct; keys at most 4 characters |
| 100,000 random moves in a 1,000-item list, checked every 1,000 moves | order correct; average key 7 characters, longest 14 to 17 |
| Always insert into the same gap | grows about one character per six inserts: 19 after 100, 169 after 1,000, 836 after 5,000 |
| Rebalance 5,002 rows in one `UPDATE … FROM json_each(order_keys_between(…))` | order kept; longest key 4 again; 24 ms |
| Insert between two neighbours in pure SQL | correct, one statement |
| Cost of `order_key_between` through SQLite and the Swift binding | about 0.6 to 1.1 µs per call |

Fuzzing (`Results/linux-x86_64-fuzz.txt`): 2 million arbitrary inputs and 2 million
calls with valid key pairs, no sanitizer report and every returned key in order, **once
inputs are checked strictly first**.

## Finding: the library over-reads on keys with unknown digits

`validate_order_key` checks only the first character, the length and a trailing zero,
not that the other characters are base62 digits. `generate_key_between` then looks
the unknown digit up in its digit table, gets -1, and reads before the table:
`generate_key_between(NULL, "b0!")` is a global-buffer-overflow read under
AddressSanitizer. Other invalid inputs return keys in the wrong order without an error.

The binding closes this: every key that comes from SQL must consist of base62 digits
only, be at most 1024 bytes and pass the library's check, otherwise the function
fails with `invalid order key`. Keys the library returns longer than 1024 bytes fail
with `order key too long; rebalance the list`. The fuzzer shows the library is clean
behind that gate. The bug should still be reported upstream with the reproducer above.

## Assessment

- Fits the rule "keep the engine constant, add C functions": about 700 lines of C, no
  dependencies, no global mutable state beyond the allocator hook, deterministic.
- The value is ordering in SQL: insert or move between neighbours, bulk keys and a
  rebalance in one statement, a `CHECK` on validity, an ordinary index on the key.
- It needs our own strict binding (above) and a fuzz test in CI. The algorithm is
  small enough that a Swift implementation registered as a 1.7 Swift SQL function
  would be a real alternative; the C version is faster per call and works the same
  on every platform with the pinned engine.

## Run

```sh
swift build -c release && .build/release/OrderKeySpike --out Results/linux-x86_64.json
cd Fuzz && clang -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all \
  -I ../Sources/CSpikeEngine/vendor/fractional-indexing \
  fuzz.c ../Sources/CSpikeEngine/vendor/fractional-indexing/fractional_indexing.c -o fuzz && ./fuzz
```
