// SPDX-License-Identifier: Apache-2.0

import SQL
import SQLiteSwift
import Testing

// The upstream adapter (Swift-SQL, Adapters/SQLite) is a path-only package inside
// that repository, so a remote consumer cannot depend on it. This file repeats its
// whole value transport, unchanged in meaning: SQL text as emitted, every binding
// converted without coercion, executed in the caller's transaction.
func rawBindings(_ rendered: RenderedSQL) -> [SQLiteRawValue] {
    rendered.bindings.map { value in
        switch value {
        case .null: .null
        case .integer(let number): .integer(number)
        case .real(let number): .real(number)
        case .text(let string): .text(Array(string.utf8))
        case .blob(let bytes): .blob(bytes)
        }
    }
}

let corpus = """
    CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT NOT NULL) STRICT;
    CREATE TABLE notes (
        id INTEGER PRIMARY KEY, author_id INTEGER NOT NULL REFERENCES authors(id),
        title TEXT NOT NULL, body TEXT NOT NULL, created_on TEXT NOT NULL, score REAL,
        meta TEXT CHECK (meta IS NULL OR json_valid(meta))
    ) STRICT;
    CREATE VIRTUAL TABLE notes_fts USING fts5(title, body, content='notes', content_rowid='id');
    INSERT INTO authors (id, name) VALUES (1, 'Ada'), (2, 'Bo'), (3, 'Cy');
    INSERT INTO notes (id, author_id, title, body, created_on, score, meta) VALUES
        (1, 1, 'Garden plan', 'tomatoes and beans in the garden', '2026-03-02', 4.5, '{"tags":["home","garden"],"pinned":true}'),
        (2, 1, 'Bike repair', 'chain and brakes', '2026-03-15', NULL, '{"tags":["bike"],"pinned":null}'),
        (3, 2, 'Garden tools', 'spade, rake, garden hose', '2026-04-01', 3.0, '{"tags":[]}'),
        (4, 2, 'Taxes', 'receipts for the year', '2026-04-01', 5.0, NULL),
        (5, 1, 'Garden harvest', 'beans', '2026-05-20', 4.5, '{"tags":["garden"]}');
    INSERT INTO notes_fts (rowid, title, body) SELECT id, title, body FROM notes;
    """

func column(_ table: String, _ name: String) -> SQL.Expression {
    .column(QualifiedName([Identifier(table), Identifier(name)]))
}
func table(_ name: String, as alias: String) -> TableReference {
    TableReference(QualifiedName(name), alias: Identifier(alias))
}

/// Runs the emitted query and the hand-written one in the same read and compares
/// every raw value, including exact TEXT bytes.
func compare(_ emitted: RenderedSQL, _ handWritten: String, _ bindings: [SQLiteRawValue] = []) async throws -> [SQLiteRawRow] {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: [SQLiteMigration(version: 1, name: "corpus", sql: corpus)])
    do {
        let (a, b) = try await database.read { tx throws(SQLiteError) in
            (try tx.queryRaw(emitted.sql, rawBindings(emitted)), try tx.queryRaw(handWritten, bindings))
        }
        await database.close()
        print("emitted: \(emitted.sql)")
        #expect(a.map(\.values) == b.map(\.values))
        #expect(!a.isEmpty)
        return a
    } catch {
        await database.close()
        throw error
    }
}

@Suite("Emitted projections match hand-written SQL")
struct EmittedProjectionTests {
    @Test("Aliased join with a bound filter and a total order")
    func aliasedJoin() async throws {
        let (n, a) = (table("notes", as: "n"), table("authors", as: "a"))
        let query = Select {
            column("n", "id").as("note_id"); column("n", "title"); column("a", "name").as("author")
        }
        .from(n)
        .join(Join(.inner, a, constraint: .on(column("a", "id").eq(column("n", "author_id")))))
        .where(column("n", "created_on").greaterThanOrEqual(Bind(.text("2026-03-10"))))
        .orderBy([OrderingTerm(.expression(column("a", "name"))), OrderingTerm(.expression(column("n", "created_on"))),
                  OrderingTerm(.expression(column("n", "id")))])
        let rows = try await compare(try query.emit(), """
            SELECT n.id AS note_id, n.title, a.name AS author FROM notes AS n JOIN authors AS a ON a.id = n.author_id
            WHERE n.created_on >= ? ORDER BY a.name, n.created_on, n.id
            """, [.text(Array("2026-03-10".utf8))])
        #expect(rows.first?.columnNames == ["note_id", "title", "author"])
        #expect(rows.count == 4)
    }

    @Test("Grouped aggregate over a LEFT JOIN")
    func groupedAggregate() async throws {
        let query = Select {
            column("a", "name")
            AggregateCall(.count, column("n", "id"))
            AggregateCall(.total, column("n", "score"))
            AggregateCall(.average, column("n", "score"))
        }
        .from(table("authors", as: "a"))
        .join(Join(.left, table("notes", as: "n"), constraint: .on(column("n", "author_id").eq(column("a", "id")))))
        .groupBy([column("a", "id")])
        .orderBy([OrderingTerm(.expression(AggregateCall(.count, column("n", "id")).sqlExpression), direction: .descending),
                  OrderingTerm(.expression(column("a", "name")))])
        let rows = try await compare(try query.emit(), """
            SELECT a.name, count(n.id), total(n.score), avg(n.score) FROM authors AS a
            LEFT JOIN notes AS n ON n.author_id = a.id GROUP BY a.id ORDER BY count(n.id) DESC, a.name
            """)
        #expect(rows.last?.values == [.text(Array("Cy".utf8)), .integer(0), .real(0), .null])
        // Unaliased result names are the expression text, which differs between
        // emitted and hand-written SQL: map by position, or alias every column.
        #expect(rows.first?.columnNames == ["name", #"count("n"."id")"#, #"total("n"."score")"#, #"avg("n"."score")"#])
    }

    @Test("Window over dates with an explicit tie-breaker")
    func window() async throws {
        let month = SQL.Expression.call(.strftime, [.bind(.text("%Y-%m")), column("n", "created_on")])
        let order = [WindowOrdering(column("n", "created_on")), WindowOrdering(column("n", "id"))]
        let query = Select {
            month.as("month"); column("n", "id")
            SQL.Expression.window(.rowNumber, over: WindowSpec(partitionBy: [month], orderBy: order))
        }
        .from(table("notes", as: "n"))
        .orderBy([OrderingTerm(.expression(column("n", "created_on"))), OrderingTerm(.expression(column("n", "id")))])
        _ = try await compare(try query.emit(profile: .f2c), """
            SELECT strftime(?, n.created_on) AS month, n.id,
                   row_number() OVER (PARTITION BY strftime(?, n.created_on) ORDER BY n.created_on, n.id)
            FROM notes AS n ORDER BY n.created_on, n.id
            """, [.text(Array("%Y-%m".utf8)), .text(Array("%Y-%m".utf8))])
    }

    @Test("JSON projection keeps SQL NULL, JSON null and missing members apart")
    func json() async throws {
        let meta = column("n", "meta")
        let query = Select {
            column("n", "id")
            SQL.Expression.binary(meta, .jsonValue, .bind(.text("$.tags[0]")))
            SQL.Expression.call(JSONFunction.type, [meta, .bind(.text("$.pinned"))])
        }
        .from(table("notes", as: "n"))
        .orderBy([OrderingTerm(.expression(column("n", "id")))])
        let rows = try await compare(try query.emit(profile: .f2d), """
            SELECT n.id, n.meta ->> ?, json_type(n.meta, ?) FROM notes AS n ORDER BY n.id
            """, [.text(Array("$.tags[0]".utf8)), .text(Array("$.pinned".utf8))])
        #expect(rows.map { $0.values[2] } == [.text(Array("true".utf8)), .text(Array("null".utf8)), .null, .null, .null])
    }

    @Test("FTS5 MATCH with a bm25 rank and a rowid tie-breaker")
    func ftsRank() async throws {
        let rank = SQL.Expression.fts5(.bm25, table: Identifier("notes_fts"))
        let query = Select { column("n", "id"); rank.as("rank") }
            .from(TableReference(QualifiedName("notes_fts")))
            .join(Join(.inner, table("notes", as: "n"), constraint: .on(column("n", "id").eq(column("notes_fts", "rowid")))))
            .where(SQL.Expression.column(QualifiedName("notes_fts")).matches(Bind(.text("garden"))))
            .orderBy([OrderingTerm(.expression(rank)), OrderingTerm(.expression(column("n", "id")))])
        let rows = try await compare(try query.emit(profile: .f2d), """
            SELECT n.id, bm25(notes_fts) AS rank FROM notes_fts JOIN notes AS n ON n.id = notes_fts.rowid
            WHERE notes_fts MATCH ? ORDER BY bm25(notes_fts), n.id
            """, [.text(Array("garden".utf8))])
        #expect(Set(rows.map { $0.values[0] }) == [.integer(1), .integer(3), .integer(5)])
    }
}
