# Proposal: vector search in SQLiteSwift (V1, #66)

Status: draft for discussion. Nothing here is implemented in the library. It
builds on the measurements and remedies in [README.md](README.md) and on the
`IsolatedEngine` trait (#78).

## Constraints this proposal keeps

- The core stays free of package dependencies, and the default dependency graph stays empty.
- The public API is frozen for 1.x, so everything below is additive. Default behaviour, the default engine and existing databases are unchanged.
- SQL plus ordered bindings stays the interface: no ORM, no query builder. Vector search is SQL the caller writes, using SQLite-Vector's functions.
- No global registration (`sqlite3_auto_extension`) and no loadable extensions. No raw `sqlite3*` handle in the public API.
- Transaction closures stay synchronous and `@Sendable`.

## 1. Packaging: a `SQLiteVector` trait

- A new trait, `SQLiteVector`, off by default. It enables `IsolatedEngine`, because on Apple platforms the extension can only be compiled into the vendored engine. It adds no package dependency.
- The vendored SQLite-Vector sources move into the isolated engine target, unmodified, with hashes and a verify script as in this experiment.
- `Scripts/generate-isolated-prefix.sh` also prefixes the extension's external helpers (85 today), so no unprefixed symbol remains.
- THIRD_PARTY_NOTICES.md gains SQLite-Vector (Apache-2.0) and FP16 (MIT). The owner approved the MIT notice.
- Kernels are SSE2 on x86_64 and NEON on arm64. AVX2 and AVX-512 need per-file ISA flags, which the root package does not use. That limit is documented, and upstream runtime dispatch (`__attribute__((target))`) is a later option.

## 2. Configuration: declared vector columns

```swift
public struct SQLiteVectorColumn: Sendable, Hashable {
    public enum Element: Sendable, Hashable { case float32 }        // more after qualification
    public enum Metric: Sendable, Hashable { case cosine, l2, dot }
    public var table: String
    public var column: String
    public var dimension: Int
    public var element: Element
    public var metric: Metric
}

extension SQLiteConfiguration {
    /// Vector columns to initialize on every connection. Empty (default): SQLite-Vector
    /// is not registered at all. Available with the SQLiteVector trait only.
    public var vectorColumns: [SQLiteVectorColumn]
}
```

What happens at open, with the trait and a non-empty list:

1. The writer registers SQLite-Vector before its authorizer is installed. This creates `_sqliteai_vector` if it is missing (remedy 1).
2. Migrations run, so vector tables can be created in an ordinary migration.
3. The writer calls `vector_init` for each declared column. A mismatch in table, column or dimension fails the open with a typed error.
4. Each reader registers before its authorizer and calls `vector_init`. Neither step writes. Readers are opened after migrations today, so the order already fits.
5. Confined sources and images register only if `_sqliteai_vector` exists in the file. Otherwise they fail closed: the open succeeds, and vector functions are unavailable (`no such function`). Nothing writes to a read-only or sealed file.

Quantization (`vector_quantize`) writes metadata, so it is writer-only, and confined sources refuse it. A maintenance call could wrap it later; until then it is SQL in a write.

`SQLiteEffectiveSettings` gains `vectorExtensionVersion: String?` and `vectorBackend: String?`, so a host can see what it runs.

## 3. Typed embeddings: `SQLiteEmbedding`

SQL cannot validate float bits, and SQLite-Vector validates only query vectors (remedy 2). So the writer has to validate values before they reach SQL:

```swift
public struct SQLiteEmbedding: Sendable, Hashable {
    /// Validates count == dimension, every value finite, and a non-zero norm
    /// (cosine). Throws SQLiteError with a reason naming the first bad element.
    public init(_ values: [Float], dimension: Int) throws(SQLiteError)
    public var values: [Float] { get }
    /// Little-endian FLOAT32 bytes, as SQLite-Vector stores them.
    public var sqliteValue: SQLiteValue { get }
    /// Reads and validates a stored BLOB (length, finiteness).
    public init(_ value: SQLiteValue, dimension: Int) throws(SQLiteError)
}
```

`SQLiteEmbedding` is available without the trait, because it is plain data and storage. Hosts bind it like any other value. Model, revision, format, metric and source revision are ordinary columns the schema owns. Schemas add a portable guard:

```sql
emb BLOB NOT NULL CHECK (typeof(emb) = 'blob' AND length(emb) = 4 * 384)
```

## 4. Queries stay SQL

The documentation and the developer kit get three recipes, each tested against an exact reference:

- **Exact top-k:** `vector_full_scan(t, c, ?, k)`.
- **Filtered top-k:** the streaming form with `WHERE …`, `ORDER BY distance, id` and `LIMIT k`. Never filter the result of a global top-k (remedy 3). It costs about one full scan: 1.2–1.4× the global top-k measured.
- **Hybrid:** FTS5 `bm25` and vector ranks fused by reciprocal rank fusion. The fusion is spelled out: constant 60, the best 50 of each list, ties by id. The scoped variant puts the filter into both lists.

No helper builds these statements. A small, pure Swift `reciprocalRankFusion` over id lists could be offered for hosts that fuse outside SQL. That is optional.

## 5. Placement: two options

| | A: in `SQLiteSwift`, behind the trait | B: separate product `SQLiteSwiftVector` |
| --- | --- | --- |
| Public surface | `vectorColumns` and `SQLiteEmbedding` in the core module | Same types in a new product; the core gets a `package`-level per-connection setup hook (not public) |
| Consumer import | none extra | `import SQLiteSwiftVector` |
| Core change | registration code under `#if SQLiteVector` | a generic internal hook, no vector code |
| Risk | the trait grows the core | a second product to version and document |

Recommendation: **B**. It keeps the core free of extension-specific code. Package-level access also keeps the setup hook from becoming public API.

## Open questions

1. Placement A or B, given the existing product boundaries (core, Models, Server bridges, JSON codecs)?
2. Does an embedding value type already exist elsewhere in the platform for consumers without SQLite? If so, `SQLiteEmbedding` should convert from it rather than define a second one.
3. With the trait, Apple apps link the vendored engine instead of the system SQLite: about 1 MB more code and a different SQLite version than the OS. Is that acceptable for app consumers, or should vector search be server/Linux first?
4. Is failing closed acceptable for read-only and image sources? They would have no vector search unless the file already carries `_sqliteai_vector`.
