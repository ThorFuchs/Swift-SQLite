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

Observed boundaries (SQLite 3.54.1 vendored, Swift-JSON 1.10.0, 1.14.1 and 2.0.0):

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

## Paths and patches

SQLite paths belong to the engine; the other notations are standards that Swift-JSON
implements. They look alike but aren't interchangeable, and SQLiteSwift translates none
of them. `Experiments/DocumentConsumer` runs them side by side on the same text.

| | SQLite path | JSON Pointer (RFC 6901) | JSONPath (RFC 9535) |
| --- | --- | --- | --- |
| Member `a/b` | `$."a/b"` | `/a~1b` | `$['a/b']` |
| Last element | `$.items[#-1]` | none; the index must be known | `$.items[-1]` |
| Selects | at most one place | exactly one place | a list, also with `[*]`, `..` and filters |
| `0` | `[0]` is an index, `."0"` a name | `/0` is either, depending on the value | `[0]` is an index, `['0']` a name |
| Nothing there | SQL NULL | an error | an empty list |

A wrong notation isn't always an error. `body -> '/items/0'` looks for a member with that
name, and `body -> '$[''a.b'']'` looks for an array index in an object; both return SQL
NULL. `[*]`, `..` and `[-1]` do fail.

| Change | SQLite | JSON Patch (RFC 6902) | Merge patch (RFC 7396) |
| --- | --- | --- | --- |
| Put 9 before the first element | `json_array_insert` where the engine has it (the vendored one does); `json_insert` does nothing and `json_set` overwrites | `add` at `/t/0` | only by replacing the array |
| Replace or remove what isn't there | returns the input | fails | adds it, or does nothing |
| Set a member to `null` | `json_set(x, '$.r', json('null'))` | `add` with `null` | not possible; `null` removes |
| Missing parent object | `json_set` creates it | fails | creates it |

`json_patch()` is a merge patch, not a JSON Patch. It agreed with Swift-JSON's
`JSONMergePatch` in every tested case, number spellings included. With repeated names it
changes one occurrence, while Swift-JSON refuses such text.

## Which column keeps what

| You need | Store | Kept |
| --- | --- | --- |
| The original bytes | the bytes in a BLOB, written with `executeRaw` | every byte, also whitespace, escapes and repeated names |
| The exact value | `.jsonText` | names, order and number spelling; whitespace and escapes are normalized |
| A `Codable` type | `.json(T.self)` | the value of `T`; the number spelling depends on the Swift-JSON version |
| Comparable, hashable bytes | `.canonicalJSON` | the value, if binary64 spells every number exactly; otherwise refused |
| Fast SQL access | SQLite JSONB | SQLite's own form; read it with `json(column)` |

No codec rounds a value it writes. Decoding into `Double` or `Float` takes the nearest
one, as always in Swift. With Swift-JSON 2.x, decoding into `Decimal` also rounds text with
more digits than `Decimal` holds; the codec never writes such text.

SQL NULL, JSON `null`, an absent member, `""` and `false` stay five different things. Use
`.optional(.jsonText)` for a nullable column.

## Swift-JSON 1.x and 2.x

The `SwiftJSON` trait accepts Swift-JSON 1.10 or later and 2.x. Your own manifest picks
the major version:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "<next release>", traits: ["SwiftJSON"]),
.package(url: "https://github.com/ThorFuchs/Swift-JSON.git", exact: "2.0.0"),   // or from: "1.14.1"
```

Without the second line SwiftPM picks the newest version, so a package that relied on
the trait alone moves to 2.x on `swift package update`.

| Column | Rows written with 1.x, read with 2.x | Rows written with 2.x, read with 1.x |
| --- | --- | --- |
| `.jsonText` | same value, same text | same value, same text |
| `.canonicalJSON` | same bytes | same bytes |
| `.json(T.self)` without `Decimal` or `URL` | same value | same value |
| `.json(T.self)` with `Decimal` or `URL` | same value | refused with `invalidStoredValue` |

What changes in the stored text of `.json(T.self)`:

| Swift value | 1.x | 2.x |
| --- | --- | --- |
| `Int` 100 | `1e2` | `100` |
| `Double` 2 | `2.0` | `2` |
| `Decimal` 0.1 | `{"exponent":-1,"length":1,…}` | `0.1` |
| `URL` | `{"relative":"https://example.com"}` | `"https://example.com"` |

Before you move a database to 2.x:

- **There is no way back for `Decimal` and `URL`.** Once a row is saved with 2.x, 1.x
  refuses it. Update every process that shares the database first, and keep a backup.
- **Reading never rewrites a row.** Old rows keep the 1.x form until your code saves
  them, so a table can hold both forms.
- **Check SQL that looks inside the column.** `->> '$.price'` returns an object's text
  for old rows and a number for new ones; the same applies to indexes and generated
  columns on such a path. `1e2` is a REAL and `100` an INTEGER; they compare equal up to
  2^53. Beyond that, a trailing-zero integer in the 1.x spelling
  (`9007199254740993e1`) doesn't equal the integer. To get one form, fetch each record
  and update it with 2.x in a migration step.
- **Check types that hide decoding errors.** If an `init(from:)` uses `try?` around a
  `Decimal` or `URL`, it gets nil for a 1.x row, because the codec never sees the error.
- A `URL` with a base is stored by 2.x as its absolute URL. A NaN `Decimal` can be read
  from a 1.x row but not saved with 2.x.

`Tests/SQLiteSwiftJSONTests/JSONCompatibilityTests.swift` checks these statements against
both majors, and `Experiments/SwiftJSONCompatibility` checks them from outside.
