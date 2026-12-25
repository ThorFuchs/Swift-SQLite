// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import Testing

@testable import SQLiteSwiftSearch

@Suite("Typo-tolerant search on FTS5", .timeLimit(.minutes(2)))
struct SearchDatabaseTests {
    static let titles = [
        "Die Datenbank in der Straße", "Eine Datenbankverbindung", "Herr Müller und die Strasse",
        "Datenbanken im Haus", "Frau Mueller", "Das Café",
    ]

    /// An ordinary external-content index, kept current by triggers.
    static func open(_ directory: SQLiteTemporaryDirectory, tokenizer: String) async throws -> SQLiteDatabase {
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("search.sqlite")),
            migrations: [
                SQLiteMigration(version: 1, name: "notes", sql: """
                    CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL);
                    CREATE VIRTUAL TABLE notes_fts
                        USING fts5(title, content='notes', content_rowid='id', tokenize='\(tokenizer)');
                    CREATE TRIGGER notes_insert AFTER INSERT ON notes BEGIN
                        INSERT INTO notes_fts (rowid, title) VALUES (new.id, new.title);
                    END;
                    """)
            ])
        try await database.write { tx throws(SQLiteError) in
            try tx.createSearchVocabulary("notes_words", for: "notes_fts")
            for title in titles { try tx.execute("INSERT INTO notes (title) VALUES (?)", [.text(title)]) }
        }
        return database
    }

    static func search(_ database: SQLiteDatabase, _ text: String, limit: Int = 50) async throws -> [SQLiteSearchHit] {
        try await database.read { tx throws(SQLiteError) in
            let vocabulary = try tx.searchVocabulary(from: "notes_words", folding: .german)
            return try tx.search("notes_fts", for: SearchQuery(text, vocabulary: vocabulary), limit: limit)
        }
    }

    @Test("Spellings and typing errors find the rows, exact ones first",
        arguments: ["unicode61", "unicode61 remove_diacritics 0", "unicode61 remove_diacritics 2"])
    func search(tokenizer: String) async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await Self.open(directory, tokenizer: tokenizer)
        func ids(_ text: String) async throws -> Set<Int64> { Set(try await Self.search(database, text).map(\.rowID)) }

        for spelling in ["Straße", "strasse", "STRASSE"] { #expect(try await ids(spelling) == [1, 3]) }
        for spelling in ["Müller", "mueller", "Muller"] { #expect(try await ids(spelling) == [3, 5]) }
        #expect(try await ids("cafe") == [6])

        let typo = try await Self.search(database, "datenbnak")
        #expect(typo == [SQLiteSearchHit(rowID: 1, isCorrected: true)])
        let word = try await Self.search(database, "Datenbank")
        #expect(word == [.init(rowID: 1, isCorrected: false), .init(rowID: 4, isCorrected: true)])
        #expect(try await Self.search(database, "Datenbank", limit: 1).map(\.rowID) == [1])
        #expect(try await Self.search(database, "Datenbank", limit: 0).isEmpty)

        #expect(try await ids("mueler strase") == [3])
        #expect(try await ids("mueler haus").isEmpty)
        #expect(try await ids("\" OR title:* NEAR(").isEmpty)
        await database.close()
    }

    @Test("An outdated vocabulary still finds new rows by the words as typed")
    func outdated() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await Self.open(directory, tokenizer: "unicode61")
        let old = try await database.read { tx throws(SQLiteError) in try tx.searchVocabulary(from: "notes_words") }
        try await database.write { tx throws(SQLiteError) in
            try tx.execute("INSERT INTO notes (title) VALUES ('Fahrradkeller')")
        }
        func find(_ text: String, _ vocabulary: SearchVocabulary, complete: Bool = false) async throws -> [Int64] {
            let query = SearchQuery(text, vocabulary: vocabulary, completesLastWord: complete)
            return try await database.read { tx throws(SQLiteError) in try tx.search("notes_fts", for: query).map(\.rowID) }
        }
        #expect(try await find("Fahrradkeller", old) == [7])
        #expect(try await find("Fahrrad", old, complete: true) == [7])
        #expect(try await find("Fahradkeller", old).isEmpty)
        let new = try await database.read { tx throws(SQLiteError) in try tx.searchVocabulary(from: "notes_words") }
        #expect(new.count == old.count + 1)
        #expect(try await find("Fahradkeller", new) == [7])
        await database.close()
    }

    @Test("Vocabularies and results may be larger than the default row limit")
    func large() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await Self.open(directory, tokenizer: "unicode61")
        try await database.write { tx throws(SQLiteError) in
            try tx.execute("""
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 12000)
                INSERT INTO notes (title) SELECT 'common x' || i FROM n
                """)
        }
        let before = try await database.read { tx throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM notes_words") }
        let vocabulary = try await database.read { tx throws(SQLiteError) in try tx.searchVocabulary(from: "notes_words") }
        #expect(before == .integer(Int64(vocabulary.count)))
        #expect(vocabulary.count > 12_000)
        #expect(vocabulary.matches(for: "comon").first == SearchTermMatch(term: "common", distance: 1, rowCount: 12_000))
        for text in ["common", "comon"] {
            #expect(try await Self.search(database, text, limit: 11_000).count == 11_000)
        }
        await database.close()
    }
}
