# SQLite grammar-to-Swift mapping inventory (R0)

Design date: 2026-12-16. See [architecture and baseline](README.md).
**All Swift spellings are proposed, not compiled.** Scope: SQLite 3.54.1 Linux
baseline, profile-dependent system SQLite, future isolated 3.55.0 candidate,
JSON/JSONB, FTS5, and experimental vector variants. This is a broad grammar-family
inventory, not an assertion of complete terminal-level grammar or a frozen
function registry. Every documented statement family is classified; exact
per-version grammar, signature/arity and capability ledger are F0 qualification tasks.

**Notation:** `a,b,p,q,d` are already-constructed nodes, `…` is illustrative
omission, not a valid token or fallback. Functions/constructors are deliberately
namespaced; optional convenience member spellings never change node semantics.
Stages F1 = initial query renderer; F2 = richer queries; F3 = write/schema
follow-up; G = capability-gated; Owned = existing API scope; Excluded = no syntax
surface planned; Deferred = separate experiment. F3-later and G-later are not
requirements for the initial product.

## Mapping principles

1. Result builders for repeated grammar children: projection, order terms,
   assignment list, CTE, window partitions, schema constraints, case branches.
   Modifiers for named clauses; constructors for operators and syntactic atoms.
2. Keep roles distinct: statement, relation, select item, expression, SQL
   predicate, ordering term, join constraint, aggregate/filter/window spec,
   assignment, column/table constraint, module argument. A value bind cannot be
   used as a table name or a DDL literal. Host `Bool` is not a SQL predicate.
3. No arbitrary raw fragments, hidden evaluation, implicit joins/filters or
   predicate algebra rewrites; explicit native SQL access remains unchanged.
4. Generated SQL deterministically quotes identifiers and places parameters in
   traversal order; prefer explicit node precedence/parentheses; build a typed
   capability catalogue for version-dependent functions and syntax.
5. The native engine verifies schema and query validity. Swift types enforce
   grammar/role legality where feasible, not an invented static SQLite type system.

## Foundations and expressions

Grammar/feature reference: https://www.sqlite.org/lang_expr.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| E01 | Identifier, qualified name | `SQL.Table("docs"), d.column("id"), SQL.Name(parts: …)` | F1 | Quote each part; never bind identifiers; preserve byte identity. |
| E02 | Alias, AS | `d.as("d"), expr.as("n")` | F1 | Table/column alias roles distinct; AS is syntax, not assignment. |
| E03 | *, table.* | `SQL.Star(), d.star()` | F1 | Projection wildcard, not ordinary expression; COUNT(*) has separate role. |
| E04 | NULL, INTEGER, REAL, TEXT, BLOB | `SQL.Null, SQL.Literal.integer(…), .real(…), .text(…), .blob(…)` | F1 | Explicit literals only where needed; exact storage classes; nonfinite cases tested. |
| E05 | TRUE, FALSE, CURRENT_DATE/TIME/TIMESTAMP | `SQL.True, SQL.False, SQL.CurrentTimestamp` | F2 | SQL keywords, not Swift values or evaluated clocks; name resolution and version rules. |
| E06 | ?, ?NNN, :name, @name, $name | `SQL.Bind(value), SQL.ParameterSlot(…)` | F1/F2 | F1 anonymous ? only; later preserve numbered/named sharing and sparse slots or reject. |
| E07 | =, ==, <>, !=, <, <=, >, >= | `SQL.Equal(a,b), NotEqual, LessThan, GreaterOrEqual, …` | F1 | Canonical aliases permitted; do not lower comparison with NULL to IS NULL. |
| E08 | IS, IS NOT, IS DISTINCT FROM, IS NOT DISTINCT FROM | `SQL.Is(a,b), IsNot, IsDistinctFrom, IsNotDistinctFrom` | F1/F2 | Distinct NULL-safe semantics, including TRUE/FALSE special cases. |
| E09 | IS NULL, IS NOT NULL, ISNULL, NOTNULL | `a.isNull(), a.isNotNull()` | F1 | Canonical spelling; SQL NULL not absent host Optional. |
| E10 | AND, OR, NOT | `SQL.And { … }, SQL.Or { … }, SQL.Not(a)` | F1 | Explicit nonempty SQL predicates. No host && / \|\| autotesting. |
| E11 | +,-,*,/,%, unary +/- | `SQL.Add(a,b), Subtract, Multiply, Divide, Remainder, Negate, Positive` | F1 | SQLite coercion, integer division, overflow; do not precompute. |
| E12 | &, \|, <<, >>, ~ | `SQL.BitAnd, BitOr, ShiftLeft, ShiftRight, BitNot` | F2 | SQLite integer semantics; do not use Swift shifts to fold. |
| E13 | \|\| | `SQL.Concat(a,b)` | F1 | SQLite concat operator semantics, including NULL, distinct from concat(). |
| E14 | COLLATE | `expr.collate(.binary), .collate(SQL.Collation("name"))` | F2 | Postfix; supplied name escaped; runtime availability. |
| E15 | BETWEEN, NOT BETWEEN | `SQL.Between(a, low: l, high: h), NotBetween` | F1 | Preserve single evaluation of LHS, no rewrite to comparisons. |
| E16 | IN, NOT IN (list) | `SQL.In(a, values: …), SQL.NotIn(a, values: …)` | F1 | SQLite empty-list and NULL rules; unlike existing helper; bound list sized. |
| E17 | IN/NOT IN (SELECT), table, table function | `SQL.In(a, query: q), SQL.In(a, relation: r)` | F2 | Separate operand forms, arity rules; preserve row-value semantics. |
| E18 | LIKE, NOT LIKE, ESCAPE | `SQL.Like(a,p,escape: e), SQL.NotLike(…)` | F1/F2 | Patterns are bound; engine collation/case semantics, optional escape expression. |
| E19 | GLOB, NOT GLOB | `SQL.Glob(a,p), SQL.NotGlob(…)` | F2 | Native GLOB grammar; not equivalent to LIKE. |
| E20 | MATCH, REGEXP and negated forms | `SQL.Match(a,p), SQL.Regexp(a,p), SQL.NotMatch, SQL.NotRegexp` | F2/G | MATCH depends on module; REGEXP needs registration; no Swift regex rewrite. |
| E21 | ->, ->> | `SQL.JSONArrow(a,p), SQL.JSONScalarArrow(a,p)` | F2 | Return SQL text JSON versus SQL scalar; keep separate from json_extract. |
| E22 | CASE WHEN … THEN … ELSE … END (searched/simple) | `SQL.Case { SQL.When(p,then:v) }.otherwise(v), SQL.Case(base: a) { … }` | F2 | Host if is not SQL CASE; preserve base/case evaluation. |
| E23 | CAST(expr AS type) | `SQL.Cast(a, as: SQL.TypeName("INTEGER"))` | F1 | SQLite type name and affinity, separate from Swift cast. |
| E24 | EXISTS, NOT EXISTS | `SQL.Exists(q), SQL.Not(SQL.Exists(q))` | F2 | Subquery, correlations explicit; no eager execution. |
| E25 | Scalar / correlated subquery | `SQL.Scalar(q)` | F2 | Parenthesize, preserve scope; native scalar cardinality semantics. |
| E26 | Row values (expr, expr, …) | `SQL.RowValue { a; b }` | F2 | Tuple expression is not SQL list, used in comparisons and IN. |
| E27 | Function call, variadic / star / DISTINCT arguments | `SQL.Call(.named("f")) { a; b }, SQL.CountAll(), SQL.Count(a).distinct()` | F1/F2 | Argument-role metadata, arity/profile checks; no raw SQL name or unsupported call default. |
| E28 | FILTER (WHERE …), aggregate ORDER BY | `SQL.Sum(a).filter { p }, SQL.GroupConcat(a).orderBy { b.asc() }` | F2 | Attach to call arguments, not query clause; gate feature support. |
| E29 | OVER; named / inline window | `SQL.RowNumber().over(window: …), .over("w")` | F2 | Distinct window AST, not SELECT ordering. |
| E30 | RAISE() in trigger | `SQL.Raise(.abort, message: …)` | F3 | Trigger-only role; version gate dynamic message. |
| E31 | Parenthesized expression | `SQL.Group(a)` | F1 | Emitter preserves tree/precedence; parentheses not arbitrary fragment. |

## Read statements and query structure

Grammar/feature reference: https://www.sqlite.org/lang_select.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| Q01 | SELECT expression list; ALL / DISTINCT | `SQL.Select { … }.distinct() / .all()` | F1 | Nonempty projection; duplicates retained unless DISTINCT. |
| Q02 | SELECT without FROM | `SQL.Select { SQL.Literal.integer(1) }` | F1 | No fabricated relation. |
| Q03 | FROM table, schema.table, alias | `select.from(d)` | F1 | Explicit relation; name/alias admission distinct. |
| Q04 | FROM subquery / VALUES / table-valued function | `select.from(SQL.Subquery(q).as("x")), SQL.TableFunction(…)` | F2 | Relation roles, not scalar calls; no implied LATERAL. |
| Q05 | Comma-separated FROM | `select.from { a; b }` | F2 | Explicit comma join, precedence differs from standard join in SQLite. |
| Q06 | INNER JOIN / JOIN | `select.join(b, kind: .inner).on { p }` | F1 | JOIN node with constraint; not collection join. |
| Q07 | LEFT [OUTER] JOIN | `select.join(b, kind: .left).on { p }` | F1 | ON != WHERE; null extension preserved. |
| Q08 | RIGHT/FULL OUTER JOIN | `select.join(b, kind: .right/.full).on { p }` | F2/G | Gate by engine; do not rewrite as UNION. |
| Q09 | CROSS JOIN | `select.crossJoin(b)` | F2 | Retain SQLite optimizer join-order behavior. |
| Q10 | USING (cols), NATURAL JOIN | `select.join(b, kind: .left).using { … }, .naturalJoin(b,kind: …)` | F2 | ON/USING/NATURAL mutually exclusive; no inferred columns. |
| Q11 | INDEXED BY / NOT INDEXED | `d.indexedBy("idx"), d.notIndexed()` | F2 | SQLite relation hint/requirement, not an optimization guess. |
| Q12 | WHERE | `select.where { p }` | F1 | Exactly one predicate unless explicit composition. |
| Q13 | GROUP BY | `select.groupBy { a; b }` | F1 | Ordered expression list; SQLite bare column behavior not normalized. |
| Q14 | HAVING | `select.having { p }` | F1 | Different from WHERE; native admissibility. |
| Q15 | ORDER BY expression, ordinal, alias | `select.orderBy { a.asc(); SQL.Ordinal(2).desc() }` | F1 | Literal ordinal not bound value; alias role explicit. |
| Q16 | ASC/DESC, NULLS FIRST/LAST | `a.desc().nullsLast()` | F1/F2 | OrderingTerm wrapper; NULL positioning not implicit. |
| Q17 | LIMIT / OFFSET / comma limit | `select.limit(SQL.Bind(n)).offset(SQL.Bind(o))` | F1 | Canonical OFFSET form has reversed order from comma form; preserve semantics. |
| Q18 | VALUES (…), (…) | `SQL.Values { SQL.Row { … }; SQL.Row { … } }` | F2 | Equal row arity; row source/query grammar distinct. |
| Q19 | UNION / UNION ALL / INTERSECT / EXCEPT | `SQL.Compound { q1; SQL.UnionAll(q2); SQL.Except(q3) }` | F2 | Select precedence/grouping and final ORDER/LIMIT roles. |
| Q20 | WITH CTE (column list) AS (…) | `SQL.With { SQL.CTE("x",columns: …,query: q) }.select(q2)` | F2 | Name scope; sequential CTE order; no implicit recursive expansion. |
| Q21 | WITH RECURSIVE | `SQL.With(recursive:true) { … }.select(q)` | F2 | Explicit recursion; execution budgets unchanged. |
| Q22 | AS MATERIALIZED / NOT MATERIALIZED | `SQL.CTE(…).materialized(.yes/.no)` | F2/G | Keep native planner hints; no execution changes. |
| Q23 | WINDOW name AS (…) | `select.windows { SQL.NamedWindow("w", definition: …) }` | F2 | Named inheritance, separate window ordering. |
| Q24 | PARTITION BY, window ORDER BY | `SQL.Window().partitionBy { a }.orderBy { b.asc() }` | F2 | Explicit lists, base named window possible. |
| Q25 | ROWS/RANGE/GROUPS; frame bounds, BETWEEN, EXCLUDE | `SQL.Frame(.rows, start:.unboundedPreceding,end:.currentRow).exclude(.ties)` | F2 | Bound variants: offset preceding/following, current, unbounded; EXCLUDE variants distinct. |

## Write statements and constraints

Grammar/feature reference: https://www.sqlite.org/lang_insert.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| W01 | INSERT INTO table (column list) VALUES | `SQL.Insert(into:d).columns { … }.values { SQL.Row { … } }` | F3 | Explicit columns/arity; values bound; no hidden model mapping. |
| W02 | INSERT … SELECT; DEFAULT VALUES | `SQL.Insert(into:d).select(q), .defaultValues()` | F3 | Alternatives mutually exclusive. UPSERT/RETURNING validity native. |
| W03 | INSERT OR ABORT/FAIL/IGNORE/REPLACE/ROLLBACK; REPLACE | `SQL.Insert(into:d, conflict:.ignore), SQL.Replace(into:d)` | F3 | Conflict resolution/REPLACE side effects preserved; not SQL UPDATE. |
| W04 | ON CONFLICT indexed target + optional WHERE | `insert.onConflict { SQL.IndexedColumn(a); … }.whereTarget { p }` | F3 | No inferred conflict key; expression/collation/order/index predicate explicit. |
| W05 | DO NOTHING; DO UPDATE SET … WHERE …; excluded | `conflict.doNothing(), .doUpdate { SQL.Set(a, SQL.Excluded.column("x")) }.where { p }` | F3 | Multiple conflict clauses ordered, final targetless allowed if grammar admits. |
| W06 | UPDATE table [AS alias] SET | `SQL.Update(d).set { SQL.Assign(a,v); … }` | F3 | Assignment role not equality predicate; OR conflict modifiers. |
| W07 | UPDATE FROM + WHERE | `update.from(b).where { p }` | F3 | No auto join; preserve multiple-match nondeterminism. |
| W08 | Multi-column SET (a,b) = (…) | `SQL.Assign(SQL.RowValue { a;b }, SQL.RowValue { … })` | F3 | Explicit tuple assignment. |
| W09 | DELETE FROM … WHERE | `SQL.Delete(from:d).where { p }` | F3 | No implicit filter; full table write explicit review. |
| W10 | UPDATE/DELETE ORDER BY LIMIT/OFFSET | `update.orderBy { … }.limit(…)` | F3/G | Requires build option; trigger restrictions; order not effect order. |
| W11 | RETURNING expression list, * | `insert.returning { d.column("id") }, update.returning { SQL.Star() }` | F3 | Native timing/limits; row-producing write via query in write transaction. |
| W12 | WITH before INSERT/UPDATE/DELETE | `SQL.With { … }.update(update)` | F3 | CTE syntax is not permission/read-only guarantee. |

## Schema and catalog definition

Grammar/feature reference: https://www.sqlite.org/lang_createtable.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| D01 | CREATE [TEMP] TABLE [IF NOT EXISTS] | `SQL.CreateTable(d, temporary:false, ifNotExists:true) { … }` | F3 | DDL names/schema explicit; execution via migrations policy. |
| D02 | CREATE TABLE AS SELECT | `SQL.CreateTable(d).asSelect(q)` | F3 | No implicit column constraints. |
| D03 | Column definition, type name (size/precision) | `SQL.ColumnDef("x", type:.integer), SQL.TypeName(…)` | F3 | Native declared type/affinity; STRICT whitelist. |
| D04 | Column PK [ASC/DESC] [AUTOINCREMENT], NOT NULL, UNIQUE | `SQL.ColumnDef(…).primaryKey().notNull().unique()` | F3 | Conflict clauses, SQLite ROWID alias nuance, AUTOINCREMENT restrictions. |
| D05 | DEFAULT literal/expression; COLLATE | `column.default(SQL.Literal.integer(0)), .collate(.nocase)` | F3 | DDL does not accept bind parameters; restricted structured literals only. |
| D06 | CHECK; named constraint | `SQL.Check(p).named("valid_value")` | F3 | Native SQL CHECK NULL semantics; no Swift assertion substitution. |
| D07 | Foreign key REFERENCES + columns/actions | `SQL.References(parent,columns: …).onDelete(.cascade).onUpdate(.restrict)` | F3 | Composite references, MATCH name, deferrability/INITIALLY; enforcement profile. |
| D08 | Generated ALWAYS AS (…) VIRTUAL/STORED | `column.generated(as: expr, storage:.stored)` | F3 | Native deterministic-function restrictions; cannot bind persisted expressions. |
| D09 | Table PK, UNIQUE, CHECK, FK constraints | `SQL.PrimaryKey { … }, SQL.Unique { … }, SQL.ForeignKey { … }` | F3 | Separate from column constraints; names and conflict clauses. |
| D10 | WITHOUT ROWID, STRICT | `create.withoutRowID().strict()` | F3/G | Table options; capability/version/constraint check. |
| D11 | CREATE [UNIQUE] INDEX … ON … (expr) WHERE | `SQL.CreateIndex("idx",on:d,unique:true) { … }.where { p }` | F3 | Separate IndexedTerm builder; collations/order, partial/expression index identity. |
| D12 | CREATE [TEMP] VIEW [IF NOT EXISTS] … AS SELECT | `SQL.CreateView("v", columns:…).asSelect(q)` | F3 | Column list optional, no bound parameters in definition. |
| D13 | CREATE [TEMP] TRIGGER BEFORE/AFTER/INSTEAD OF … | `SQL.CreateTrigger("t",on:d,timing:.after,event:.insert) { … }` | F3-later | Structured body of restricted statements, not script or raw fragments. |
| D14 | UPDATE OF cols, FOR EACH ROW, WHEN, OLD/NEW | `trigger.onUpdate(of: …).when { … }, SQL.Old.column(…), SQL.New.column(…)` | F3-later | Trigger-specific scope; engine restrictions and RAISE semantics. |
| D15 | CREATE VIRTUAL TABLE … USING module(args) | `SQL.CreateVirtualTable(d,using: SQL.Module(…))` | G | Module-specific syntax (FTS5/vec0/etc); no generic unchecked fragment. |
| D16 | ALTER TABLE RENAME TO / RENAME COLUMN / ADD COLUMN / DROP COLUMN | `SQL.AlterTable(d).rename(to:…), .renameColumn(…), .addColumn(…), .dropColumn(…)` | F3/G | Each action distinct; pin version for newly introduced ALTER variants. |
| D17 | DROP TABLE / INDEX / VIEW / TRIGGER [IF EXISTS] | `SQL.Drop(.table,d,ifExists:true), SQL.Drop(.index,…)` | F3 | Explicit catalog object kind and qualification. |

## Administration, transaction and statement envelope

Grammar/feature reference: https://www.sqlite.org/lang.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| A01 | BEGIN [DEFERRED/IMMEDIATE/EXCLUSIVE], COMMIT/END, ROLLBACK | `Inventory only; SQLiteDatabase.read/write` | Owned | Transaction boundary owned by package; do not emit executable control through DSL. |
| A02 | SAVEPOINT / RELEASE / ROLLBACK TO | `Existing transaction API/policy; later SQL.Savepoint syntax if admitted` | Owned | Savepoint allowed by package subject to checks; no hidden savepoint. |
| A03 | ATTACH / DETACH | `No executable DSL in initial profile` | Excluded | Connection/file policy, confinement; explicit future authorization only. |
| A04 | PRAGMA schema.name [= value] / (arg) | `Existing settings/maintenance API; typed SQL.Pragma only for allowlisted reads` | Owned/G | PRAGMA is not a generic function; distinguish read/write, no bypass. |
| A05 | ANALYZE / REINDEX | `SQL.Analyze(target: …), SQL.Reindex(target: …) design-only` | Owned | Maintenance policy; native optional targets. |
| A06 | VACUUM [schema] [INTO filename] | `Existing vacuum(into:) + maintenance policy` | Owned | Not general statement in transaction; path handling remains package. |
| A07 | EXPLAIN / EXPLAIN QUERY PLAN | `SQL.Explain(q, kind:.queryPlan)` | F2/G | Testing/diagnostic only; output not stable public schema. |
| A08 | Comments, semicolon, statement lists | `One AST statement, fixed formatting; script API separate` | Excluded | No raw comments/fragments, no multi-statement concatenation. |
| A09 | Loadable extensions / sqlite3 APIs | `No SQL DSL surface` | Excluded | OMIT_LOAD_EXTENSION remains; static extension registration separately qualified. |

## Native function families (representative complete role mapping, not exhaustive signature registry)

Grammar/feature reference: https://www.sqlite.org/lang_corefunc.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| FN01 | Scalar text/bytes: length, octet_length, substr, instr, replace, trim variants, upper/lower, unicode, char, hex/unhex, quote, format, concat/concat_ws | `SQL.Function.length(a), .substr(a,b,c), or checked SQL.Call(.named(…))` | F1/F2/G | Explicit function name/arity; no Swift String semantics substitution. |
| FN02 | Numeric/NULL/control: abs, round, min/max scalar, coalesce, ifnull, nullif, iif/if, sign, typeof, likelihood/likely/unlikely | `SQL.Function.coalesce { … }, .nullif(a,b), .call(…)` | F1/F2/G | Version/arity checks, no eager folding. min/max scalar vs aggregate distinct roles. |
| FN03 | Storage/utilities: random, randomblob, zeroblob, changes, total_changes, last_insert_rowid, sqlite_version/source_id/compileoption_* | `SQL.Function.random(), .zeroBlob(n), .call(…)` | F2/G | Nondeterministic/connection-sensitive results not cached by DSL. Size limits native. |
| FN04 | Date/time: date,time,datetime,julianday,unixepoch,strftime,timediff | `SQL.DateTime.datetime(a,modifiers: …), .strftime(format,a,…)` | F2/G | Explicit modifiers/UTC/time representation; no host calendar. |
| FN05 | Aggregates: count,sum,total,avg,min,max,group_concat,string_agg | `SQL.Count(a), SQL.CountAll(), SQL.Sum(a), SQL.Aggregate(…)` | F1/F2/G | NULL/empty/overflow/ordering native, FILTER/DISTINCT/ORDER roles. |
| FN06 | Windows: row_number,rank,dense_rank,percent_rank,cume_dist,ntile,lag,lead,first_value,last_value,nth_value; aggregate OVER | `SQL.RowNumber().over(…), SQL.WindowFunction(…)` | F2/G | Keep frame and filter restrictions; not all functions honor frame. |
| FN07 | Math and percentile/median | `SQL.Call(.named("sqrt")), SQL.Aggregate(.named("percentile_cont"),…)` | G | Optional compile flags, extension or version; probe actual availability. |
| FN08 | Custom scalar/aggregate/window function | `SQL.RegisteredFunction(name, role:…, arity:…)` | G | Explicit capability registry; execution/registration separate, no arbitrary code assumptions. |
| FN09 | Table-valued functions incl. pragma_* | `SQL.TableFunction(knownSignature) { … }` | F2/G | Relation result shape, authorization rules; not interchangeable with scalar. |

## JSON and JSONB

Grammar/feature reference: https://www.sqlite.org/json1.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| J01 | json(), jsonb(), json_valid(), json_error_position() | `SQL.JSON.text(a), .binary(a), .valid(a, flags:…), .errorPosition(a)` | F2/G | JSONB opaque SQLite BLOB, validity flags/version; not RFC8785. |
| J02 | json_extract, jsonb_extract, ->, ->> | `SQL.JSON.extract(a, paths: …), .extractBinary(…), SQL.JSONArrow/JSONScalarArrow` | F2/G | Multiple paths/return types, JSON null vs SQL null vs missing. |
| J03 | json_array, json_object, jsonb_array, jsonb_object | `SQL.JSON.array { … }, .object { SQL.JSONField(key,value) }, binary variants` | F2/G | Preserve SQL value vs JSON result provenance; don't stringify values automatically. |
| J04 | json_insert/set/replace and jsonb variants | `SQL.JSON.set(a) { SQL.JSONAssignment(path,value) }, .insert/.replace (binary explicit)` | F2/G | Ordered path/value pairs, no host deep merge; path syntax checked or bound. |
| J05 | json_remove / jsonb_remove, json_patch / jsonb_patch | `SQL.JSON.remove(a,paths: …), .patch(a,b), binary variants` | F2/G | SQLite patch semantics; not RFC6902 JSON Patch; path order preserved. |
| J06 | json_type, json_array_length, json_quote, json_pretty | `SQL.JSON.type(a,path:…), .arrayLength(…), .quote(a), .pretty(a,indent:…)` | F2/G | Version/arity and distinction between JSON null and missing. |
| J07 | json_group_array/object and jsonb_* aggregate variants | `SQL.JSON.groupArray(a), .groupObject(key,value), binary variants` | F2/G | Aggregate modifiers explicit; not Swift dictionary. |
| J08 | json_each/tree and jsonb_each/tree | `SQL.JSON.each(a,path:…).as("j"), .tree(…), binary variants` | F2/G | Table-valued; output fields key,value,type,atom,id,parent,fullkey,path, hidden json/root. Binary walkers need 3.51+. |
| J09 | JSON path grammar including dynamic path and literal path | `SQL.JSONPath.bound(…), SQL.JSONPath.literal(checkedPath)` | F2 | Use bound paths for dynamic/untrusted data; static literal for expression indexes; engine handles supported syntax. |
| J10 | Generated columns/partial or expression index over JSON | `SQL.CreateIndex(…) { SQL.JSON.extract(d.column("meta"), paths: [.literal(…)]) }` | F3/G | Expression-index identity, JSON value affinity and deterministic function restrictions. |

## FTS5 full text

Grammar/feature reference: https://www.sqlite.org/fts5.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| T01 | CREATE VIRTUAL TABLE … USING fts5(columns,options) | `SQL.FTS5.createTable(…) { SQL.FTS5.Column("body"); SQL.FTS5.Tokenize(…); … }` | G | Typed option variants: UNINDEXED, tokenizer, prefix, detail, columnsize, content/content_rowid; gate optional newest options. |
| T02 | table MATCH query / column MATCH query | `SQL.FTS5.match(table: f, query: SQL.Bind(search)), SQL.Match(f.column("body"),…)` | F2/G | Bind FTS query as SQL value; separate FTS grammar and cost; table identifier not alias by default. |
| T03 | FTS5 table-valued query / equality form | `SQL.FTS5.search(f,query: …,rank: …), SQL.Equal(f.matchName,…)` | G | Preserve exact FTS5 grammar, not generic WHERE lowering. |
| T04 | bm25(table, weights…), rank, highlight, snippet, fts5_get_locale | `SQL.FTS5.bm25(f,weights: …), f.rank, .highlight(…), .snippet(…), .locale(…)` | G | FTS-only auxiliary role; bm25 lower is better; capability guard locale. |
| T05 | Full-text search strings: phrase, prefix, NEAR, column filter, AND/OR/NOT | `SQL.Bind(queryText) initially; future independent FTSQuery structured value` | G-later | SQL injection binding does not escape FTS grammar or ensure literal search; separate budget/policy. |
| T06 | Special FTS5 INSERT commands (rebuild, optimize, merge, delete, integrity-check, config) | `SQL.FTS5.Command(…) design-only` | Owned/G | Write/maintenance only, table/content synchronization responsibility explicit. |

## Vector and hybrid search (experimental, no selected provider)

Grammar/feature reference: https://github.com/sqliteai/sqlite-vector

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| V01 | SQLite-Vector vector_init(table,column,options) | `SQL.Vector.initColumn(table: SQL.Bind("docs"), column: SQL.Bind("emb"), options: …)` | G | Function arguments are names as TEXT, not SQL identifiers; explicit admin operation. |
| V02 | vector_quantize / vector_quantize_preload | `SQL.Vector.quantize(…), .preload(…)` | G | Provider state and write/setup policy; option strings structured where feasible. |
| V03 | vector_full_scan(table,column,query,k) | `SQL.Vector.fullScan(table:…,column:…,query: SQL.Bind(embedding),k:…).as("v")` | G | Table-valued function with provider-defined rowid/distance, bytes/dimension/metric explicit. |
| V04 | vector_quantize_scan(table,column,query,k) | `SQL.Vector.quantizedScan(…)` | G | Separate exact vs approximate/quantized semantics, no silent fallback. |
| V05 | sqlite-vec CREATE VIRTUAL TABLE USING vec0(… float/int8/bit[dim] …) | `SQL.Vec0.createTable(…) { SQL.Vec0.Embedding(…,dimension:…,metric:…) }` | G | Provider-specific module grammar, do not alias SQLite-Vector. |
| V06 | vec0 embedding MATCH … AND k = … ORDER BY distance | `select.from(v).where { SQL.And { SQL.Match(v.column("embedding"), SQL.Bind(bytes)); SQL.Equal(v.column("k"), SQL.Bind(k)) } }.orderBy { v.column("distance").asc() }` | G | Provider knn constraints; no generic vector search semantics. |
| V07 | vec_quantize_int8, vec_quantize_binary, vec_distance_cosine | `SQL.Vec.quantizeInt8(…), .quantizeBinary(…), .cosineDistance(…)` | G | Pinned provider signatures, version/metric checks; not substitute another distance. |
| V08 | Hybrid rank fusion: CTE, FTS bm25, vector TVF, row_number, UNION ALL, SUM | `Compose existing CTE/window/union/aggregate DSL nodes` | G | No invented HybridSearch operator, scores/tie breaks explicit SQL. |
| V09 | Future ANN, alternative engines and Tantivy | `No current SQL syntax guarantee` | Deferred | Provider-specific API/model pending experiment; no made-up SQL extensions. |

## Additional modules and boundaries

Grammar/feature reference: https://www.sqlite.org/vtab.html

| ID | SQL form | Suggested Swift DSL | Stage | Semantics / qualification |
| --- | --- | --- | --- | --- |
| X01 | RTree / RTree_i32 and geometry functions | `Module-specific schema and optional checked Call` | G | Not planned default; only if compile/registration/profile qualified. |
| X02 | Other virtual tables / dbstat / series / optional functions | `Explicit capability signature + TableFunction` | G | Do not claim module available on system engines. |
| X03 | Incremental BLOB I/O, image/backup/sync, SQLite Session | `Existing/new storage-specific APIs outside SQL AST` | Excluded | C APIs, not SQL syntax. SQL BLOB and zeroblob stay expressions. |
| X04 | Turso, DataFusion, Tantivy | `Future independently qualified dialect or provider adapter` | Deferred | No cross-dialect equivalence claim, SQL semantics remain provider-native. |

## Source and verification index

- SQLite language and grammar diagrams: https://www.sqlite.org/lang.html
- Expressions and precedence: https://www.sqlite.org/lang_expr.html
- SELECT / WITH / windows: https://www.sqlite.org/lang_select.html ;
  https://www.sqlite.org/lang_with.html ; https://www.sqlite.org/windowfunctions.html
- INSERT / UPDATE / DELETE / UPSERT / RETURNING:
  https://www.sqlite.org/lang_insert.html ; https://www.sqlite.org/lang_update.html ;
  https://www.sqlite.org/lang_delete.html ; https://www.sqlite.org/lang_upsert.html ;
  https://www.sqlite.org/lang_returning.html
- Schema/constraints/index syntax and ALTER:
  https://www.sqlite.org/lang_createtable.html ; https://www.sqlite.org/lang_createindex.html ;
  https://www.sqlite.org/lang_altertable.html ; https://www.sqlite.org/lang_createtrigger.html
- Core & aggregate/date/math functions:
  https://www.sqlite.org/lang_corefunc.html ; https://www.sqlite.org/lang_aggfunc.html ;
  https://www.sqlite.org/lang_datefunc.html ; https://www.sqlite.org/lang_mathfunc.html
- JSON and FTS5: https://www.sqlite.org/json1.html ; https://www.sqlite.org/fts5.html
- Vector syntax checked against the repository's separate experiment
  [README](https://github.com/ThorFuchs/Swift-SQLite/blob/50bb84d22225ab288c48116b0b23169129ffaf92/Experiments/VectorSpike/README.md)
  and its [actual SQL fixture](https://github.com/ThorFuchs/Swift-SQLite/blob/50bb84d22225ab288c48116b0b23169129ffaf92/Experiments/VectorSpike/Sources/VectorSpike/main.swift);
  provider sources: https://github.com/sqliteai/sqlite-vector and https://github.com/asg017/sqlite-vec.
- Runtime capability checks must use pinned engine documentation and build tuple,
  not the rolling web syntax alone. The table above deliberately classifies
  unfamiliar/optional language additions as gated. No assumed support for new
  SQL features merely because current docs describe them.

## Design decisions still open

- Names, namespace and role-specific builder shapes, static typed schema opt-in;
  whether reusable expression nodes need type erasure or limited generics.
- Byte-exact value/literal policies, explicit parameter slots vs initial
  anonymous bindings; renderer limits and typed diagnostics.
- Version-specific grammar/capability ledger, module/registered-function
  signatures, optional SQL importer (not on forward path).
- Function aliases and canonical SQL spelling policy: normalize spelling only
  if meaning, bind order, expression-index identity and provider behavior are
  preserved. Do not normalize distinct SQL operations merely because fixtures
  yielded equal results.
