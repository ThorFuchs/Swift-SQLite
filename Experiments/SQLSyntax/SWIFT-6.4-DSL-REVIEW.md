# SQL syntax projection R1 — Swift 6.4 language/DSL architecture review

Date: 2026-12-16. Design only; no Swift compiler available in this review
environment. All Swift declarations and call sites below are sketches, not
compilation evidence. R0 witnesses (host SQLite 3.55.0, 30 PASS / 2 HOLD) remain
unchanged. Do not infer native DSL or provider qualification.

## Package decision proposal

Prefer a dedicated Swift-SQL repository with a small engine-independent module
named `SQL` (subject to provisioning/name review). This recommendation
follows the 132-family R0 grammar inventory: SQL syntax is a language surface,
not a storage or transaction engine. Start with Swift 6.4 language mode 6,
macOS 15, iOS 18, Linux; WASI compile/runtime qualification where possible.
No dependency on SQLiteSwift, CSQLite, DataFusion, SwiftUI, Foundation
unless justified, SwiftSyntax, or external runtime packages for the core.
Pure deterministic emission and immutable Sendable values; no actors, I/O,
reflection, database connection, model persistence or optimizer.

Dependency direction:

```text
Swift-SQLite opt-in adapter ----> SQL <---- Swift-Columnar opt-in adapter
SQLite transaction/bind values   |        DataFusion/Arrow execution
                                 |
                       syntax + dialect emission
```

Preserve Swift-SQLite's existing dependency-free default, frozen API and
transaction/model contracts. Explicitly qualify SwiftPM graph (including
disabled traits), or put bridges in separate adapter products/packages if
necessary. No new dependency on shipping core now. The R0 public issue #60
and mapping branch remain the SQLite integration evidence and handoff, not
the eventual JavaScript/C/Rust-backed engine. Do not create the new repo
without owner provisioning. Do not publish private architecture links.

Candidate package layout (one core module initially, internal file boundaries,
not separate module explosion):

```text
Swift-SQL/
  Package.swift
  Sources/SQL/
    Syntax/             # statement, relation, expr, clause, grammar roles
    DSL/                # builders, immutable modifiers, convenience constructors
    Dialects/           # common SQL grammar, SQLite profile, independent extensions
    Emission/           # deterministic checked text and ordered binds
  Tests/SQLTests/       # engine-free compiler/AST/emission tests
  Experiments/          # A/B/C builders, generic/macro and performance witnesses
```

Optional future macro product/plugin and importer tools are separate from the
core. Engine testing can run inside respective consumer repos or a separate
harness with pinned engines. Core must not depend back on SQLite's
`SQLiteValue`; introduce a narrow portable bind representation (NULL,
Int64, Double, String, byte array, with explicit raw/engine-specific extensions
only after qualification). SQL literals are distinct from bind values;
integer widths, decimals, bytes, encoding, special floats, JSONB blobs and
provider types must not be silently coerced. Dialects/adapter issue typed
unsupported diagnostics. Preserve deterministic bind ordering and slot
identity; no claim that one SQL string runs on two dialects.

## WWDC26 ContentBuilder — what to borrow

Apple's public ContentBuilder is a typealias of ViewBuilder; Xcode 27 unifies
content builders and shifts per-build-method conformance constraints into
conditional conformances on resulting content (e.g. TupleContent). The
SwiftUI API can target earlier supported releases; the underlying Swift
language is not a new special-purpose SQL/ContentBuilder keyword. Do not
import SwiftUI or reproduce its private compiler/runtime implementation.
Borrow the principle: reduce repeated overload constraints and normalize
content once at a well-defined grammar boundary. Keep explicit SQL roles,
because a projection, ORDER BY term, assignment and WHERE expression are
different grammar positions.

Sources: [ContentBuilder](https://developer.apple.com/documentation/swiftui/contentbuilder);
[WWDC26 What's new in SwiftUI](https://developer.apple.com/videos/play/wwdc2026/269/);
[Apple TN3211](https://developer.apple.com/documentation/technotes/tn3211-resolving-swiftui-source-incompatibilities-for-state-and-contentbuilder);
[SwiftUI Group Lab](https://developer.apple.com/videos/play/wwdc2026/8006/).

## Core DSL grammar: typed edges, not type-level SQL execution

1. **Syntax representation.** Start with closed recursive, copyable enum nodes
   and structs for statement, relation, expression, selection item,
   ordering term, join constraint, assignment, case arm, window/frame,
   CTE and DDL/module roles. Keep metadata/context separate. The entire
   generated SQL syntax is inspectable; do not make a runtime string
   fragment or closure the canonical AST. A node stores SQL operators,
   names, literal kinds and ordered children. Recursive enum indirection,
   arrays and value semantics are fine; do not promise allocations absent.
2. **Thin typed convenience.** A generic `Column<Value>` and optionally
   `Expression<Value>` or role wrapper can expose declared Swift/SQL codec
   expectations, but SQLite dynamic storage classes, affinity, NULL,
   aggregate result types and outer joins remain native. A static schema
   declaration is not proof of actual database schema. Permit explicit
   unknown/dynamic SQL expression paths. No full phantom type state for
   every clause/schema or per-dialect feature in every signature.
3. **SQL roles.** Separate `SQLExpression`, `SelectionItem`, `OrderingTerm`,
   `Relation`, `Assignment`, `Statement`, `ColumnName`, `Identifier`,
   `Parameter`. Constructors or conversion methods give a node its
   grammar role. A projection alias is not an alias of a relation.
   WHERE accepts SQL predicates and explicit scalar truth expressions
   where native dialect allows them; no Swift Bool reinterpretation.
   Use named `.eq(`/`.isNull()`/ `.isDistinctFrom(` and SQL.And/Or
   constructors first. Do not overload Swift Equatable == or &&/|| by
   default, since they are host semantics and could cause inference
   ambiguity/short-circuiting. Optional operator sugar needs separate
   tests and must generate the same node.
4. **Named clauses.** Select { ... }.from(...).where { ... }.groupBy { ... }
   is a value-built query, not append-as-you-go text. One clause per
   grammar position; diagnose duplicates rather than overwrite/merge.
   Render canonical clause order. Use typed join constraint constructors
   preserving ON/USING/NATURAL; no inferred schema or filter. A deliberately
   small staged type for a required relation/complete join is worth
   testing only when it prevents common invalid states without generics
   multiplying across the whole chain.
5. **Bindings and naming.** Explicit Bind(value), Literal(value), Identifier
   with qualified components; distinguish SQL NULL from missing host
   Optional, SQL predicate unknown, JSON null and missing JSON path.
   Never auto-inline a Swift String or interpret as SQL. No implicit
   SQL type coercion based on Swift types. Host if/for selects/generates
   AST children; SQL CASE/AND/OR are database execution nodes.

## Result-builder alternatives — measure, do not assume

A. **Normalized role-list builder (preferred first baseline).** One generic
implementation with a role-specific element; small wrappers/projectors allow
legal expressions to be used in given roles. Collect homogeneous typed nodes
into arrays early. Role-specific `buildExpression` normalizes allowed
inputs. `buildBlock(_ components: Component...)`, `buildOptional`,
`buildEither`, `buildArray` support host conditionals and loops; a smaller
fixed-arity overload for 0/1 only if useful. Validate empty lists and max
nodes at appropriate role boundary. For large inputs, measure concatenation
cost and use an internal linear accumulator/checked reserve; no unbounded
memory claims for user-executed loop bodies. Candidate syntax, not compiled:

```swift
@resultBuilder
enum SQLListBuilder<Element> {
    static func buildExpression(_ value: Element) -> [Element] {
        [value]
    }
    static func buildBlock(_ components: [Element]...) -> [Element] {
        components.flatMap { $0 }
    }
    static func buildOptional(_ component: [Element]?) -> [Element] {
        component ?? []
    }
    static func buildEither(first component: [Element]) -> [Element] {
        component
    }
    static func buildEither(second component: [Element]) -> [Element] {
        component
    }
    static func buildArray(_ components: [[Element]]) -> [Element] {
        components.flatMap { $0 }
    }
}
```

This tests the simplest role list mechanics; production needs bounded
accumulation and role adapters (e.g. column -> selection item), not arbitrary
coercion or raw syntax. A fixed `@SQLListBuilder<SelectionItem>` closure
would produce a known concrete syntax list. Generic attribute spelling
and projected expression inference must be compiler-qualified.

B. **ContentBuilder-inspired deferred role check with parameter packs.**
Explore a shared `SQLContentBuilder` returning lightweight
`SQLContent<each Item>` (possibly conditional branch/optional wrappers);
use conditional conformance when each member supports a requested content
role, checked at clause consumer boundary. Use `repeat each` and pack
iteration (SE-0393/0408) to avoid arbitrary arity overloads and support
heterogeneous lists. Normalize once to the same AST; do not expose nested
tuple types or require global generic state in public AST. This is a
language-design experiment, not a guarantee that every conditional
conformance/pack combination type-checks. For dynamic `for` and conditional
content, compare branch wrappers vs normalized lists. Do not weaken role
admission to unconstrained Any.

C. **Partial block.** Evaluate `buildPartialBlock(first:)` and
`buildPartialBlock(accumulated:next:)` (SE-0348) as a third builder strategy,
where it removes overload sets or improves incremental inference. Avoid
left-deep generic types, repeated copying or quadratic array concatenation.
Use explicit iterative flattening or normalized list storage when helpful.

Pick the simplest approach whose compile-time diagnostics and performance
win in actual Swift 6.4 harness. Prefer A if B/C complexity offers no clear
benefit. All strategies must generate the identical normalized AST and SQL/binds
for the same fixture. Parameter packs may separately be useful in typed
projection/adaptor APIs, but do not equate statically known output tuple with
arbitrary SQL row shape or record persistability. Multiple clause roles remain
different even with a shared builder implementation.

## Macro / type system / ownership decisions

| Feature | Disposition | Why |
| --- | --- | --- |
| Result builders, typed immutable modifiers, enums/structs | Core | Ordinary Swift compilation, direct AST emission |
| Generics, associated types, opaque types | Selectively core | Type/role wrappers, schema descriptors; immediately normalize expensive generic trees |
| Conditional conformances | Spike | ContentBuilder-inspired shared content, role boundaries |
| Parameter packs + for-in pack iteration | Spike | Heterogeneous projection and function argument lists; avoid overload caps |
| Integer generic parameters (SE-0452) | Deferred | Fixed vector dimensionality/arity in opt-in feature only; most SQL has runtime cardinality |
| Attached member/extension macros | Optional | Generate explicit typed schema columns/descriptors from declared names and value types |
| Freestanding expression macros | Optional/deferred | Literal-only name/path diagnostics or SQL literal import later; not a new parser requirement |
| `@dynamicMemberLookup` | Selective spike | Typed key paths or emitted named descriptors, reject accidental unchecked string fields by default |
| Swift 6 typed throws + Sendable | Core | Closed diagnostics and immutable value boundary; no hidden async work |
| Borrowing/consuming, Span, InlineArray, Iterable | Measurement only | Internal renderer/storage optimizations if measured; no unnecessary noncopyable public AST |
| `@inlinable` / specializes | Measurement only | Cross-module cost/ABI trade-offs; no blanket annotations |
| `@diagnose`, Swift 6.4 module selector | Optional ergonomics | No core correctness dependency |
| SwiftUI, Observation/SwiftData, dynamic callable/Any, custom execution engine | Excluded core | Platform dependencies, alternate semantics or policy |

The macro should generate types/declarations equivalent to a hand-written
explicit schema descriptor, not generate DDL or map objects to persistence.
Candidate (not compiled; exact macro roles/name API open):

```swift
@SQLSchema("documents")
struct DocumentSchema {
    @SQLField("id") var id: Int64
    @SQLField("title") var title: String
    @SQLField("created_at") var createdAt: Int64
    @SQLField("category") var category: String?
}
let d = DocumentSchema.table.as("d")  // generated typed descriptor surface
let query = SQL.Select {
    d.id
    d.title
    d.createdAt
}
.from(d)
.where { d.category.eq(SQL.Bind("travel")) }
.orderBy { d.createdAt.desc(); d.id.asc() }
.limit(SQL.Bind(20))
```

A schema macro declaration retains exact SQL names even when spelling differs
from Swift; no default name conversion without explicit opt-in. Descriptor
types and SQL aliasing must be separate from stored row/value types; macro
expansion cannot verify database schema, dynamic SQL type affinity or
outer-join nullability by itself. Hand-written descriptor must work identically
with the macro disabled (including no SwiftSyntax dependency in default graph).
A macro plugin runs on the build host; qualify SwiftPM host toolchain,
compile time, dependency isolation (trait support or separate package) and
WASI target compilation before opt-in. No SwiftUI/SwiftSyntax imports in
core. Avoid requiring runtime reflection or compile-time DB/network access.
Do not start with a string-to-SQL macro/parsing problem.

## F1 compiler and performance qualification design

Run in isolated Swift 6.4 toolchain, record exact patch, OS/arch, configuration,
package graph, command, wall/CPU time and observable results. Use the same
source-generated fixture corpus for A/B/C; role-invalid specimens must fail
compilation (separate negative harness not shipped in normal tests), and
unsupported/dynamic grammar roles produce typed errors at emission/native
prepare. Tests on macOS and Linux, iOS 18 target compile, WASI if available
(presence of a compiler feature does not guarantee target SDK availability);
test macOS 15 deployment floor. Do not infer WASI compatibility from Linux.

- Sizes: 1/5/20/100/500 projections and predicates; mixed columns/functions/
  aliased expressions, nested clauses, optional/if/else/for branches; fixed
  and runtime-length lists; long nested expressions with explicit limits.
- Diagnostics: wrong clause role, relation where expression expected,
  duplicate clause, invalid join constraint, wrong parameter kind,
  empty projection, ambiguous overloads, invalid identifier, invalid
  literal-only positions, macro-generated name collision, mismatched
  declared type, SQL NULL/Optional distinctions.
- Measure clean and incremental typechecking/build times, peak memory,
  release binary size/dependency count, inference/IDE completion quality,
  emitted AST/text/bind equivalence, runtime throughput and allocation/size
  behavior across renderer input lengths. Record reproducible timings
  (multiple runs and environment), no invented speed targets.
- Use Swift Testing snapshots/structural equality plus independent native
  SQLite witnesses (R0; expand) and later DataFusion common subset.
  Do not compare strings alone or claim dialect equivalence. Native
  engine still validates SQL, connection policy and dynamic schemas.
- Resource limits include SQL UTF-8 bytes, AST depth/node counts, bind count
  and total bind bytes; avoid memory blow-up during builder/renderer passes
  where feasible, reject before further allocation, and don't imply a
  result builder can sandbox arbitrary Swift code.
- Phase boundary: F1 minimal macro-free A baseline first, B/C as comparative
  experiments, choose on evidence; F2 expand grammar and typed descriptor
  probes; macro and typed projection enhancements after core gate;
  SQL parser/source import later only. No package API freeze or dependency
  changes merely from design approval.

## Language references (reviewed)

- [Swift 6.4 release](https://www.swift.org/blog/swift-6.4-released/)
- [SE-0289 Result builders](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0289-result-builders.md)
- [SE-0348 Partial blocks](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0348-buildpartialblock.md)
- [SE-0393 Parameter packs](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0393-parameter-packs.md)
- [SE-0408 Pack iteration](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0408-pack-iteration.md)
- [SE-0389 Attached macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0389-attached-macros.md)
- [SE-0382 Expression macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0382-expression-macros.md)
- [SE-0402 Extension macros](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0402-extension-macros.md)
- [SE-0452 Integer generics](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0452-integer-generic-parameters.md)
- [SE-0516 Iterable](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md)

All language proposals are design inputs; their existence is not evidence that
the illustrative APIs, cross-product of generic features, macro expansion
or platform floor will compile unchanged.
