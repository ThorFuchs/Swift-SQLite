# SQL syntax projection — architecture experiment

Status: **design/mapping only, no Swift API qualification** (2026-12-16).
Base main: `57e5063bb584c343d70843277741f6977acc59c3`, released package 1.6.0.
No change to the package manifest, runtime API, vendored engine, existing CI or defaults.

## Goal

Express admitted SQLite SQL as native Swift value types, result builders and modifiers.
The SQL grammar, not Swift collection algebra or an ORM, is authoritative. The
first deliverable is forward-only: construct a syntax tree, then render one
SQL statement plus ordered typed bind values. No parser, macro, external
dependency, code generator, optimizer or second engine is needed. A separate
future SQL-to-Swift authoring/import tool is optional. No claim to cover SQL:2023
or every SQLite dialect production at the first milestone.

[Grammar-to-Swift mapping](GRAMMAR-MAPPING.md) is a broad design inventory;
names are speculative, not frozen or compiled. [DSL specimens](DSL-SPECIMENS.md) illustrate end-to-end syntax pairs. [Reference witnesses](reference_witnesses.py)
are independent handwritten SQL checks, not a Swift renderer test. Host SQLite 3.55.0: 30 PASS, 2 HOLD (vector provider / native Swift). See [actual receipt](REFERENCE-RESULTS.json).

## R1 Swift 6.4 language review

See [modern Swift DSL review](SWIFT-6.4-DSL-REVIEW.md): recommend a standalone engine-independent Swift-SQL package (owner provisioning pending); compare normalized role builders, ContentBuilder-inspired conditional conformance/parameter packs and partial blocks. Macro/schema conveniences are optional later, no macro dependency in the forward core. This is a design pass; native implementation remains HOLD.

## Baseline and capability profiles

| Profile | Status / evidence |
| --- | --- |
| Current Linux | Vendored, unmodified SQLite 3.54.1; FTS5 enabled; extension loading omitted. See [manifest](../../Package.swift) and [provenance](../../Sources/CSQLiteSwift/PROVENANCE.md). |
| Current Apple | System SQLite (macOS 15+, iOS 18+); version/build/feature variability. No promise of 3.54.1 features. |
| Isolated engine | Planned, gated by coexistence and symbol-prefixing experiment; SQLite 3.55.0 is a candidate (issue #57), not main's shipped engine. |
| Native JSON and JSONB | JSON SQL tests already in package; JSONB operations and table-valued variants need capability gates (3.45.0 and 3.51.0 respectively). Do not confuse SQLite JSONB with canonical RFC 8785 blobs. |
| Full-text | FTS5 on Linux; verify on Apple/confinement profiles. FTS5 query expressions have their own grammar. |
| Vector | Separate experimental branch `claude/vector-spike-1797286302`, head `50bb84d22225ab288c48116b0b23169129ffaf92`: compares SQLite-Vector 1.2.0 with sqlite-vec v0.1.9, statically registered. Neither is admitted on main. Cover both syntax families explicitly; don't infer a winner. |
| Alternative search/backend | Turso and Tantivy evaluation on docs branch `2109f219ba505a86a334ffbe47e304e709e4b735`; not currently SQL capabilities. |
| Other optional SQLite features | Math, percentile, RTree, tokenizer variants, REGEXP, user functions, UPDATE/DELETE LIMIT and virtual modules gated by build, registration and actual prepare/execute probes. No automatic discovery grants privileges. |

A runtime capability receipt must include engine source id, version, compile options,
registered functions/modules, representative harmless prepare/execute probes,
connection mode and confinement rules. A version minimum is insufficient. Never
change engine or bypass confinement when a capability is unavailable. The DSL
can construct an AST offline; validation against a capability profile is separate
from actual connection authorization and native prepare/execute.

## Proposed architecture

```text
Swift source (ordinary compiler)
  -> result builders / immutable value nodes (grammar roles)
  -> statement AST (no execution or database handle)
  -> bounded SQL emitter (quote identifier parts; append bind values)
  -> SQL + [SQLiteValue] (or explicitly qualified raw-bind mode)
  -> SQLiteTransaction.query / execute / queryRaw / executeRaw
```

Prototype as an isolated experiment, not a new product or dependency in the
shipping manifest. Candidate namespace `SQL` (e.g. `SQL.Select`), final module
name undecided. Favor struct/enums and role-specific builders over an oversized
single expression protocol, reflection, macros or generic type explosions. At
first, statements may use a small closed recursive enum tree underneath thin
typed wrappers. Nodes are Sendable where their payloads permit; rendering is
pure and synchronous. No transaction or actor captured by a node.

Illustrative API (not compiled):

```swift
let d = SQL.Table("documents").as("d")
let query = SQL.Select {
    d.column("category")
    SQL.CountAll().as("n")
    SQL.Sum(d.column("size_bytes")).as("bytes")
}
.from(d)
.where {
    SQL.Equal(d.column("status"), SQL.Bind("active"))
}
.groupBy { d.column("category") }
.having { SQL.GreaterThan(SQL.CountAll(), SQL.Bind(1)) }
.orderBy { SQL.CountAll().desc() }

let statement = try query.emit(profile: profile)
let rows = try transaction.query(statement.sql, statement.bindings)
```

A clause chain stores named clause roles; it does not append tokens in arbitrary
modifier order. Emitter renders legal SQLite precedence/order, explicit
parentheses whenever necessary. Clause duplication must be diagnosed, not
silently overwritten or combined; explicit AND/OR nodes are required. Builders
collect projection items, order terms, assignments, CTEs, etc. Host if/for
constructs syntax only; SQL conditional logic uses CASE, not a host if.
No automatic joins, entity graph, implicit type affinity, Swift Bool
short-circuiting, or inferred persistence. Allow known schema descriptors later,
but never claim compile-time validation of unknown schema.

## Existing-package seam and compatibility

- Reuse `SQLiteValue` and `SQLiteIdentifier` semantics at the adapter boundary.
  Qualified identifiers are separate parts; quoting "schema.table" as a single
  identifier is not qualification. Preserve byte identity, Unicode spelling and
  escaping. Reject invalid/NUL identifiers according to existing rules.
- Existing `SQLitePredicate` (see
  [implementation](../../Sources/SQLiteSwift/SQLitePredicate.swift)) intentionally
  rejects comparisons to NULL and lists containing NULL; empty NOT IN lowers to
  IS NOT NULL. Native SQLite permits these and defines empty NOT IN as true even
  for a NULL left operand. Thus do not reuse its lowering as full SQL semantics.
  Keep its behavior/API stable; any adapter is narrow and explicitly named.
- Existing `SQLiteJSONPath` is a checked, index-friendly path subset, not the
  entire SQL JSON path language. Distinguish SQL binds for dynamic paths from
  explicitly rendered grammar literals for expression-index identity. Never
  interpolate unchecked input.
- Bind **values**; literal-only positions (DDL defaults, partial indexes, module
  arguments) require explicitly typed literal/grammar nodes, not arbitrary text.
  Repeated parameter identity is separately modeled; initial emitter may
  require anonymous positional slots and reject unsupported forms.
- `SQLiteTransaction` owns execution, read/write checks, budgets, cancellation,
  single-statement preparation and truthful commit outcome; the renderer never
  opens or configures a connection. `query` for row-returning DML (RETURNING)
  still needs a write transaction. Raw bindings are optional and must preserve
  byte-exact TEXT. No new write/observation behavior.
- Transaction control, maintenance, migrations and source confinement remain
  existing APIs/policies. Syntax inventory includes these but not permission to
  run them. The current roadmap says no ORM or query builder; scope this
  experiment as an opt-in SQL syntax/serialization facade only, not a general
  query-builder/ORM product. A later roadmap/product approval must explicitly
  resolve that wording.

## Implementation stages and acceptance

F0 (this design): classify grammar, capability variants, examples and risks;
every group has one explicit disposition. F1: isolated Swift 6.4 experiment:
SELECT projections, FROM, expressions, bind ordering, aliases, WHERE, grouping,
order, limit, explicit joins. No SQL parser or package changes. F2: independent
handwritten SQL oracle, then broader SELECT grammar (CTEs, compound queries,
windows, subqueries, JSON/FTS). F3: DML/RETURNING and DDL syntax with disposable
fixtures; extension adapters only after their engine profile is qualified.
Deferred: SQL source import, parser and canonical Swift source emission.

Gate F1/F2: compiled Swift tests on native macOS/Linux; iOS compile witness;
deterministic SQL + binds, exact storage-class values (including NULL), intentional
ordering, duplicate rows, invalid syntax, precedence, engine error and scope
preservation. Add negative cases: identifier quoting/injection, hostile bind
values, unknown capabilities, forbidden statements, depth/node/SQL-byte/bind
limits (enforce before unbounded allocation; no fallback to raw fragments).
Test expression-index lookup planning for literal paths separately from bound
paths. Compare raw rows and DML effects, not text equality alone. Measure compile
time, binary/dependency footprint, emission cost and IDE ergonomics. If a
feature is unavailable, record HOLD rather than making it look qualified.

Follow [AGENTS.md](../../AGENTS.md): frozen public API, Swift 6.4, no core
dependencies, no amalgamation modifications, existing tests, concurrency and
DocC gates before a PR. No merge or release authorization from this experiment.
