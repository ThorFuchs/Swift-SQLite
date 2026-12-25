// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLiteSwift
import SQLiteSwiftModels
import SQLiteSwiftTesting
import Testing

@testable import SQLiteSwiftSearch

struct Article: SQLiteFilterableRecord, Hashable {
    var id: String
    var title: String
    var body: String
    var status: String
    var year: Int
    var summary: String?

    static let idColumn = SQLiteColumn("id", \Article.id, .text)
    static let titleColumn = SQLiteColumn("title", \Article.title, .text)
    static let bodyColumn = SQLiteColumn("body", \Article.body, .text)
    static let statusColumn = SQLiteColumn("status", \Article.status, .text)
    static let yearColumn = SQLiteColumn("year", \Article.year, .int)
    static let summaryColumn = SQLiteColumn("summary", \Article.summary, .optional(.text))

    static let descriptor = SQLiteRecordDescriptor(
        table: "articles", key: idColumn,
        columns: titleColumn, bodyColumn, statusColumn, yearColumn, summaryColumn
    ) { row throws(SQLiteError) in
        Article(
            id: try row.value(idColumn), title: try row.value(titleColumn), body: try row.value(bodyColumn),
            status: try row.value(statusColumn), year: try row.value(yearColumn), summary: try row.value(summaryColumn))
    }

    static let filterColumns: [SQLiteFilterColumn<Article>] = [
        .init(\.status, statusColumn), .init(\.year, yearColumn), .init(\.summary, summaryColumn),
    ]

    static let index = SQLiteSearchIndex(
        "articles_search", table: "articles", rowID: "number",
        fields: [SQLiteSearchField("title", weight: 5), "body"], folding: .german)

    static let all = [
        Article(id: "a", title: "Die Datenbank", body: "Eine Straße in Köln", status: "published", year: 2024),
        Article(id: "b", title: "Verbindungen", body: "Die Datenbankverbindung steht", status: "published", year: 2025),
        Article(id: "c", title: "Herr Müller", body: "wohnt in der Hauptstrasse, neben der Datenbank", status: "draft", year: 2026, summary: "x"),
        Article(id: "d", title: "Datenbanken im Haus", body: "Frau Mueller", status: "published", year: 2026, summary: "y"),
    ]
}

@Suite("Searcher", .timeLimit(.minutes(2)))
struct SearcherTests {
    static func open(_ directory: SQLiteTemporaryDirectory) async throws -> SQLiteDatabase {
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("search.sqlite")),
            migrations: [
                SQLiteMigration(version: 1, name: "articles", sql: """
                    CREATE TABLE articles (
                        number INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, title TEXT NOT NULL, body TEXT NOT NULL,
                        status TEXT NOT NULL, year INTEGER NOT NULL, summary TEXT, revision INTEGER NOT NULL, incarnation BLOB NOT NULL
                    )
                    """),
                SQLiteMigration(version: 2, name: "search") { tx throws(SQLiteError) in
                    try tx.createSearchIndex(Article.index)
                },
            ])
        _ = try await database.writeRecords(Article.all.map { .insert($0) })
        return database
    }

    static func withSearcher(
        lifetime: Duration = .zero, _ body: (SQLiteSearcher, SQLiteDatabase) async throws -> Void
    ) async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await open(directory)
        try await body(SQLiteSearcher(database, index: Article.index, vocabularyLifetime: lifetime), database)
        await database.close()
    }

    @Test("Closer matches come first, then relevance with the field weights")
    func order() async throws {
        try await Self.withSearcher { searcher, _ in
            let hits = try await searcher.search("Datenbank", as: Article.self)
            // a and c hold the word, and the title of a weighs more. b and d hold longer words.
            #expect(hits.prefix(2).map(\.item.id) == ["a", "c"])
            #expect(Set(hits.dropFirst(2).map(\.item.id)) == ["b", "d"])
            #expect(hits.map(\.match) == [.word, .word, .beginning, .beginning])
            #expect(try await searcher.search("verbindung").map(\.match) == [.beginning])
            #expect(try await searcher.search("bankverbindung").map(\.match) == [.part])
            // A corrected word finds longer words too, like the word without the error.
            #expect(try await searcher.search("datenbnak").map(\.match) == [.corrected, .corrected, .corrected, .corrected])
            var wordsOnly: SQLiteSearchRequest = "datenbnak"
            wordsOnly.matching = .typos
            #expect(Set(try await searcher.search(wordsOnly).map(\.id)) == [1, 3])
        }
    }

    @Test("Spellings, parts in folded form and several words")
    func words() async throws {
        try await Self.withSearcher { searcher, _ in
            let expected: [(String, Set<Int64>)] = [
                ("Müller", [3, 4]), ("mueller", [3, 4]), ("MULLER", [3, 4]), ("strasse", [1, 3]), ("Straße", [1, 3]),
                ("koeln", [1]), ("mueler haus", [4]), ("köln verbindung", []),
                ("", []), ("  ", []), ("\" OR title:* NEAR(", []), ("*", []),
            ]
            for (text, rows) in expected {
                let found = try await searcher.search(SQLiteSearchRequest(text))
                #expect(Set(found.map(\.id)) == rows, "\(text)")
            }
        }
    }

    @Test("Matching options, limit, offset and invalid requests")
    func options() async throws {
        try await Self.withSearcher { searcher, _ in
            var request: SQLiteSearchRequest = "Datenbank"
            request.matching = []
            #expect(try await searcher.search(request).map(\.id) == [1, 3])
            request.matching = .all
            let all = try await searcher.search(request).map(\.id)
            #expect(all.count == 4)
            var paged: [Int64] = []
            request.limit = 1
            for offset in 0..<5 {
                request.offset = offset
                paged += try await searcher.search(request).map(\.id)
            }
            #expect(paged == all)
            var invalid = [SQLiteSearchRequest](repeating: "a", count: 4)
            invalid[0].limit = 0
            invalid[1].offset = -1
            invalid[2].snippetLength = 65
            invalid[3].suggestionLimit = -1
            for request in invalid {
                await #expect(throws: SQLiteError.self) { try await searcher.search(request) }
            }
        }
    }

    @Test("Filters apply before the limit, as SQLitePredicate and as #Predicate")
    func filters() async throws {
        try await Self.withSearcher { searcher, _ in
            // The index has a column "title" too; the filter means the source table's.
            let request = SQLiteSearchRequest("Datenbank", filter: .equals("title", "Herr Müller"), limit: 1)
            #expect(try await searcher.search(request).map(\.id) == [3])

            let recent = 2025
            let hits = try await searcher.search(
                "datenbank", as: Article.self, where: #Predicate { $0.status == "published" && $0.year >= recent })
            #expect(Set(hits.map(\.item.id)) == ["b", "d"])
            var both: SQLiteSearchRequest = "datenbank"
            both.filter = .equals("year", 2026)
            #expect(try await searcher.search(both, as: Article.self, where: #Predicate { $0.status == "published" }).map(\.item.id) == ["d"])
        }
    }

    @Test("Filters reach into JSON documents")
    func documents() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let index = SQLiteSearchIndex("entries_search", table: "entries", rowID: "number", fields: ["title"])
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: directory.file("entries.sqlite")), migrations: [
            SQLiteMigration(version: 1, name: "entries") { tx throws(SQLiteError) in
                try tx.executeScript("""
                    CREATE TABLE entries (number INTEGER PRIMARY KEY, slug TEXT NOT NULL UNIQUE, title TEXT NOT NULL, frontmatter TEXT NOT NULL);
                    INSERT INTO entries (slug, title, frontmatter) VALUES
                        ('a', 'Swift databases', '{"lang": "en", "draft": true}'), ('b', 'Database tests', '{"lang": "en"}'),
                        ('c', 'Datenbank', '{"lang": "de"}'), ('d', 'A database', '{"lang": "en", "draft": null}');
                    """)
                try tx.createSearchIndex(index)
            }
        ])
        var request: SQLiteSearchRequest = "databse"
        request.filter = .and([.equals("frontmatter", path: "$.lang", "en"), .missing("frontmatter", path: "$.draft")])
        let entries = try await SQLiteSearcher(database, index: index)
            .search(request, columns: ["slug"]) { row throws(SQLiteError) in try row.text(0) }
        #expect(entries.map(\.item) == ["b"])
        await database.close()
    }

    @Test("Snippets mark the match that found the row")
    func snippets() async throws {
        try await Self.withSearcher { searcher, _ in
            func marked(_ text: String) async throws -> [String] {
                var request = SQLiteSearchRequest(text)
                request.snippetLength = 4
                return try await searcher.search(request).flatMap { hit in
                    let snippet = try #require(hit.snippet)
                    return snippet.highlights.map { String(snippet.text[$0]) }
                }
            }
            let (spelled, corrected) = (try await marked("koeln"), try await marked("hauptstrase"))
            #expect(spelled == ["Köln"])
            #expect(corrected == ["Hauptstrasse"])
            let plain = try await searcher.search("koeln")
            #expect(plain.count == 1 && plain[0].snippet == nil)
        }
    }

    @Test("Items from columns, and suggestions as people write the words")
    func columns() async throws {
        try await Self.withSearcher { searcher, _ in
            var request: SQLiteSearchRequest = "Herr Mül"
            request.suggestionLimit = 3
            let results = try await searcher.search(request, columns: ["title", "year"]) { row throws(SQLiteError) in
                "\(try row.text(0)) \(try row.integer(1))"
            }
            #expect(results.map(\.item) == ["Herr Müller 2026"])
            // "müller" and "mueller" are one word, offered in the spelling that was begun.
            #expect(results.suggestions == [.init(text: "Herr müller", kind: .completion)])
            await #expect(throws: SQLiteError.self) { try await searcher.search("a", columns: []) { _ in 0 } }
        }
    }

    @Test("The index follows inserts, updates, deletes and rollbacks")
    func current() async throws {
        try await Self.withSearcher { searcher, database in
            func ids(_ text: String) async throws -> [Int64] { try await searcher.search(.init(text)).map(\.id) }
            #expect(try await ids("fahradkeller").isEmpty)
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("UPDATE articles SET title = 'Fahrradkeller' WHERE number = 1")
                try tx.execute("DELETE FROM articles WHERE number = 3")
            }
            #expect(try await ids("fahradkeller") == [1])
            #expect(try await ids("hauptstrasse").isEmpty)
            await #expect(throws: SQLiteError.self) {
                try await database.write { tx throws(SQLiteError) in
                    try tx.execute("UPDATE articles SET title = 'Kellerassel' WHERE number = 1")
                    throw .invalidArgument("stop")
                }
            }
            #expect(try await ids("kellerassel").isEmpty)
            #expect(try await ids("fahradkeller") == [1])
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("INSERT INTO articles_search (articles_search, rank) VALUES ('integrity-check', 1)")
            }
        }
    }

    @Test("Words that are new to the index are found as typed while the known words are kept")
    func lifetime() async throws {
        try await Self.withSearcher(lifetime: .seconds(3600)) { searcher, database in
            try await searcher.prepare()
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("UPDATE articles SET title = 'Fahrradkeller' WHERE number = 1")
            }
            #expect(try await searcher.search("Fahrradkeller").map(\.id) == [1])
            #expect(try await searcher.search("fahrr").map(\.id) == [1])
            #expect(try await searcher.search("fahradkeller").isEmpty)
        }
    }

    @Test("More words and hits than the default row limit")
    func large() async throws {
        try await Self.withSearcher { searcher, database in
            try await database.write { tx throws(SQLiteError) in
                try tx.execute("""
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 12000)
                    INSERT INTO articles (id, title, body, status, year, revision, incarnation)
                    SELECT 'n' || i, 'common x' || i, '', 'draft', 1, 1, zeroblob(16) FROM n
                    """)
            }
            for text in ["common", "comon", "x1"] {
                var request = SQLiteSearchRequest(text)
                request.limit = 10_000
                let expected = text == "x1" ? 3112 : 10_000  // x1, x1?, x1??, x1???, and x10000 to x12000
                #expect(try await searcher.search(request).count == expected)
            }
        }
    }

    @Test("Searches run side by side")
    func concurrent() async throws {
        try await Self.withSearcher { searcher, database in
            // Inside `addTask`, Swift 6.2 can't infer the type of the closure.
            @Sendable func update(_ number: Int) async throws {
                try await database.write { tx throws(SQLiteError) in
                    try tx.execute("UPDATE articles SET summary = ? WHERE number = 2", [.integer(Int64(number))])
                }
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for number in 0..<20 {
                    group.addTask {
                        let results = try await searcher.search("datenbnak")
                        #expect(results.count == 4)
                    }
                    group.addTask { try await update(number) }
                }
                try await group.waitForAll()
            }
        }
    }

    @Test("Creating checks the row ID; an index can be filled later, rebuilt and removed")
    func lifecycle() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("x.sqlite")), migrations: [])
        let index = SQLiteSearchIndex("t search", table: "my \"t", rowID: "Id", fields: ["a b"])
        try await database.write { tx throws(SQLiteError) in
            try tx.executeScript("""
                CREATE TABLE "my ""t" (id INTEGER PRIMARY KEY, "a b" TEXT); INSERT INTO "my ""t" VALUES (7, 'hello');
                CREATE TABLE u (id TEXT PRIMARY KEY, a TEXT); CREATE TABLE w (id INT PRIMARY KEY, a TEXT);
                """)
            try tx.createSearchIndex(index)
        }
        let searcher = SQLiteSearcher(database, index: index)
        #expect(try await searcher.search("helo", columns: ["a b"]) { row throws(SQLiteError) in try row.text(0) }.map(\.item) == ["hello"])
        for table in ["u", "w", "none"] {
            await #expect { try await database.write { tx throws(SQLiteError) in
                try tx.createSearchIndex(SQLiteSearchIndex("s", table: SQLiteIdentifier(table), fields: ["a"]))
            } } throws: { ($0 as? SQLiteError)?.code == .schemaMismatch }
        }
        for fields: [SQLiteSearchField] in [[], [.init("a b", weight: .nan)], [.init("a b", weight: -1)]] {
            await #expect(throws: SQLiteError.self) { try await database.write { tx throws(SQLiteError) in
                try tx.createSearchIndex(SQLiteSearchIndex("s", table: "my \"t", fields: fields))
            } }
        }
        try await database.write { tx throws(SQLiteError) in
            try tx.rebuildSearchIndex(index)
            try tx.dropSearchIndex(index)
            #expect(try tx.scalar("SELECT count(*) FROM sqlite_schema WHERE name LIKE 't search%'") == 0)
            try tx.createSearchIndex(index)
        }
        await database.close()
    }
}
