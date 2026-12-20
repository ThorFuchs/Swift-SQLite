# JSON representations and their boundaries

SQLite's JSON and JSONB functions belong to the engine. The SwiftJSON codecs
(`SQLiteSwiftJSON`, trait `SwiftJSON`) are separate contracts. Crossing between
them is always an explicit step. `Tests/SQLiteSwiftJSONTests/JSONRepresentationTests.swift`
checks each boundary (issue #65).

```text
swift test --traits SwiftJSON --scratch-path .build/profile-json --filter SQLiteSwiftJSONTests
```

| Representation | Storage | Owner | Admission | Number domain |
| --- | --- | --- | --- | --- |
| SQLite JSON text | TEXT | SQLite | `json_valid(x, 1)`: RFC 8259; duplicate names accepted | spelling kept; `->>` yields Int64 or binary64 |
| SQLite JSONB | BLOB, opaque | SQLite | `jsonb(x)` also accepts JSON5; guard with `json_valid(x, 1)` | spelling kept; `json()` returns it unchanged |
| Exact JSON text (`.jsonText`) | TEXT | Swift-JSON | strict: duplicates, JSON5 and malformed input refused | every number exactly as parsed |
| Canonical bytes (`.canonicalJSON`) | BLOB, RFC 8785 | Swift-JSON | strict and canonical; numbers must be exact in binary64 | binary64 |

Observed boundaries (SQLite 3.54.1 vendored, Swift-JSON 1.14.0):

- `.jsonText` refuses a JSONB BLOB with `invalidStoredValue`. `SELECT json(column)`
  is the explicit conversion and returns the codec's exact text, number spellings
  included (`0.10`, `1.5E3`, `-0`, `18446744073709551616`).
- SQL scalar extraction is narrower than either text form. `->>` turns
  `18446744073709551616` and `0.10` into binary64 REALs.
- Canonical bytes are JSON text in a BLOB, not JSONB (`json_valid(x, 8)` and
  `json_valid(x, 4)` are 0). SQLite's JSON functions still read them as text, so
  path queries work. A column holding canonical bytes must not declare a JSONB
  `CHECK`.
- SQLite accepts duplicate names and, through `jsonb()`, JSON5. `.jsonText` refuses
  both on read, so a value admitted only by SQLite is not an exact JSON value.
- Member names compare by Unicode scalars on both sides. NFC and NFD spellings are
  different members in SQLite and different values in Swift-JSON, and neither side
  normalizes on write.

Not covered here: JSON Pointer, RFC 9535 JSONPath, JSON Patch and merge patch
belong to Swift-JSON and are distinct from SQLite path syntax. Schema validation
belongs in an optional consumer.
