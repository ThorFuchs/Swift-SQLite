# Documents in the relational model (D1)

`Tests/SQLiteSwiftTests/DocumentCorpus.swift` defines a small synthetic corpus:
authors, documents with a stable text ID, an optimistic version and a JSONB body, and
tags derived from the body. `DocumentWorkloadTests.swift` runs it with SQLite's own
JSON functions and no SwiftJSON. Tracking issue: #65. Later search, query and
observation work reuses the corpus.

```text
swift test --filter DocumentWorkloadTests
```

## Authority

| Data | Role | Rule |
| --- | --- | --- |
| `authors` | authoritative | written directly |
| `documents.id`, `version`, `author_id` | authoritative | stable ID, version checked on every replace, `REFERENCES authors ON DELETE RESTRICT` |
| `documents.body` | authoritative | JSONB (`CHECK (json_valid(body, 8))`), admitted only from strict RFC 8259 text (`json_valid(x, 1)`) |
| `documents.status`, `title` (v2) | derived | `GENERATED ALWAYS AS (body ->> '$.…') VIRTUAL`, indexed, never written |
| `document_tags` | derived | rebuilt from `body -> '$.tags'` in the same transaction as every body write; `DocumentCorpus.tagDrift` lists disagreements |

The application owns the schema and the admission policy. SQLiteSwift only executes
the SQL; there is no document engine, schema inference or ORM.

## Representations

| Representation | Where | Round trip | Notes |
| --- | --- | --- | --- |
| Strict UTF-8 JSON text | input, `json(body)` output | whole document as stored text | `json_valid(x, 1)` is the admission gate; raw control characters are refused, escaped ones accepted |
| SQLite JSONB | `documents.body` | `json(jsonb(x)) == x` for the corpus, number text and duplicate members included | internal and opaque; never handed to a text codec without `json()` |
| Exact JSON text (SwiftJSON `.jsonText`) | optional trait | every number as written | the codec refuses a JSONB BLOB; see [JSONRepresentations.md](JSONRepresentations.md) |
| RFC 8785 canonical bytes (`.canonicalJSON`) | optional trait | the value, in canonical form | a separate contract for hashes and signatures; see the same page |

## Observed behavior (SQLite 3.54.1, vendored on Linux)

- `jsonb()` and `json()` accept JSON5 (`{title:'x',}`) and normalize it. Strict
  admission therefore needs the explicit `json_valid(x, 1)` guard.
- A malformed BLOB is refused on insert. The generated column fails to read it
  before the CHECK runs, so the error is `malformed JSON`, not a constraint error.
- Absence stays distinguishable: no row (`queryOne` returns `nil`); SQL NULL;
  absent member (`json_type` is SQL NULL); JSON null (`json_type` is `'null'`,
  `->` returns `'null'`); wrong kind (`json_type` names it). `->>` folds both
  absences into SQL NULL.
- Member names compare by bytes: NFC and NFD spellings are different members.
  Quoted paths (`'$."a.b"'`) escape dots and spaces.
- Scalar extraction is narrower than the document: integers above 2^53 stay exact
  up to Int64, larger integers become REAL, decimals become REAL. Duplicate members
  are valid text and survive the JSONB round trip; which one `->>` returns is not a
  contract.
- A write that fails after several inserts and an update leaves no change, also
  after closing and reopening the file. A migration adds a derived, indexed field
  to existing rows without rewriting them.

## Schema validation and patches

`Experiments/DocumentConsumer` is an outside package that puts its own policy on top: it
stores exact JSON text, checks every new body against a JSON Schema, applies JSON Patch and
merge patch inside the write transaction, and refuses a batch as a whole. The schema, the
patch rules and the dependency on Swift-JSON's extra products stay in that package.

```text
cd Experiments/DocumentConsumer
swift run DocumentExample
swift test
```
