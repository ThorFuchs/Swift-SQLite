# Documents with a schema and patches

An outside package for issue #65. It uses Swift-SQLite with the `SwiftJSON` trait and three
more products of Swift-JSON: `JSONSchema`, `JSONPatch` and, in the tests, `JSONPath`. Both
packages are pinned.

```text
swift run DocumentExample
swift test
```

- `Sources/DocumentStore` is the application's own policy: one table of exact JSON text, a
  JSON Schema checked before every write, JSON Patch and merge patch applied inside the
  transaction, and derived tags. A batch commits as a whole or not at all.
- `Tests/DocumentStoreTests/DocumentStoreTests.swift` checks that policy, including every way
  a batch can be refused and the state after reopening the file.
- `Tests/DocumentStoreTests/PathAndPatchTests.swift` puts SQLite paths, JSON Pointer,
  JSONPath, JSON Patch and merge patch side by side. The findings are in
  [JSONRepresentations.md](../../Documentation/JSONRepresentations.md#paths-and-patches).

SQLite's `CHECK (json_valid(body, 1))` holds for every writer. The schema holds only for
writes through `DocumentStore`: SQL that bypasses it can store any valid JSON. An application
that needs more has to keep other writers out.
