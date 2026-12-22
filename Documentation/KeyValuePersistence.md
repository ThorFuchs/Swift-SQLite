# Key-value persistence on raw transactions

Can a key-value store keep its entries in SQLite with only SQLiteSwift's raw
transaction surface? Issue #69 asks this. `Tests/SQLiteSwiftTests/KeyValueFixtureTests.swift`
answers it with a native SQL witness that has no dependency. The fixture is
disposable: SQLiteSwift ships no key-value schema, API or dependency, and a
downstream adapter owns its own schema and codec.

```text
swift test --filter KeyValueFixtureTests
```

## Fixture

```sql
CREATE TABLE kv_entries (
    map_id  BLOB NOT NULL,   -- explicit map identity
    key     BLOB NOT NULL,   -- exact key bytes
    payload TEXT NOT NULL,   -- JSON text, validated by the consumer
    PRIMARY KEY (map_id, key)
) STRICT, WITHOUT ROWID;
-- migration 2
ALTER TABLE kv_entries ADD COLUMN codec INTEGER NOT NULL DEFAULT 1;
```

Writes bind `SQLiteRawValue` through `SQLiteTransaction.executeRaw`. Reads use
`queryRaw`, which returns TEXT as the stored bytes. One row holds one entry: a map
is never serialized as a whole for each key.

## What the witness shows

| Requirement | SQLite primitive | Observed |
| --- | --- | --- |
| Exact keys | BLOB primary key, bound as `.blob` | NFC and NFD spellings are two keys. Embedded NUL and the empty key are kept. |
| Byte ordering | `ORDER BY key` on BLOB (memcmp) | Matches `[UInt8].lexicographicallyPrecedes`: a shorter prefix sorts first. |
| Isolated maps | `map_id` in the composite key | The same key in two maps gives two entries. Deleting one map leaves the other. |
| Exact payload | TEXT bound as `.text([UInt8])`, read with `queryRaw` | Whitespace, NUL and invalid UTF-8 come back byte for byte. Nothing is converted to JSONB. |
| Absence versus null | no row, `'null'`, `'""'`, `''` | Four distinct states. SQL NULL fails with `SQLITE_CONSTRAINT_NOTNULL` (1299). |
| Payload type | `STRICT` TEXT column | A BLOB payload fails with `SQLITE_CONSTRAINT_DATATYPE` (3091). |
| Insert only | plain `INSERT` | A present key fails with `SQLITE_CONSTRAINT_PRIMARYKEY` (1555). The old value stays. |
| Update only | `UPDATE … WHERE map_id = ? AND key = ?` | A missing key changes 0 rows and creates nothing. |
| Upsert | `INSERT … ON CONFLICT (map_id, key) DO UPDATE` | Fires the update trigger only: no delete and no second insert. |
| Remove with prior value | `DELETE … RETURNING payload` | Returns the old bytes, or no row when the key was absent. |
| Atomic batch | one `write` transaction | A failure in the middle rolls back every write in the batch. `writeOrRollback` discards on purpose. |
| Reopen | close, then `open` | Every key and payload byte is unchanged. |
| Migration | `SQLiteMigration` with `ALTER TABLE ADD COLUMN` | Existing bytes are kept, the table stays STRICT and WITHOUT ROWID, and old rows get `codec = 1`. |
| Size limits | `SQLiteLimits.hardMaxResultBytes` (also `SQLITE_LIMIT_LENGTH`) | Too large a bound value fails with `resultTooLarge`. A value built inside SQL fails with `tooBig`. |
| Read limits | `SQLiteQueryLimits` | Too many bytes or rows throw. A result is never truncated. |
| Uncertain commit | `commitOutcomeUnknown` | Reported once. The closure ran once and is never retried. A fresh read decides the outcome. |

## The consumer must check

- **UTF-8.** SQLite stores TEXT bytes without checking them, and `json_valid()`
  accepts invalid UTF-8 inside a JSON string. A consumer that needs valid UTF-8
  validates the bytes itself.
- **Equality by bytes.** Swift `String` compares canonically equivalent spellings
  as equal (NFC and NFD), but SQLite compares bytes. Compare the `[UInt8]` values,
  not decoded `String`s.
- **NUL in TEXT.** The SQL `length()` function counts characters only up to the
  first NUL. Use `length(CAST(payload AS BLOB))` or the raw bytes. JSON text never
  contains a raw NUL, so a payload that does is malformed input for the codec.
- **Key limits, payload admission and codec version.** These belong to the
  consumer's codec and schema. The engine only bounds total sizes.
- **Uncertain writes.** Never retry an ambiguous write automatically. Read again,
  then decide.

## Gaps

None found. The witness needs no new API: it uses only the raw binding surface,
transactions, migrations and the limits of the released 1.7.0 surface.
Downstream work is still separate. Admitting the adapter, its codec revision and
its Apple lanes stays with the adapter's owner. A green native witness does not
admit them. One external consumer is validated only after that admission, with
exact resolved revisions.
