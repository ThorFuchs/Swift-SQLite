import Foundation
import SQLiteSwift
import SQLiteSwiftSearch

let path = FileManager.default.temporaryDirectory
    .appending(path: "\(UUID()).sqlite").path

let index = SQLiteSearchIndex(
    "books_search", table: "books",
    fields: [SQLiteSearchField("title", weight: 5), "summary"],
    folding: .german)

let configuration = SQLiteConfiguration(path: path)
let database = try await SQLiteDatabase.open(configuration, migrations: [
    SQLiteMigration(version: 1, name: "books", sql: """
        CREATE TABLE books (
            id INTEGER PRIMARY KEY, title TEXT NOT NULL, summary TEXT NOT NULL)
        """),
    SQLiteMigration(version: 2, name: "search") { tx throws(SQLiteError) in
        try tx.createSearchIndex(index)
    },
])

try await database.write { tx throws(SQLiteError) in
    for (title, summary) in [
        ("Datenbanken verstehen", "Tabellen, Indizes und Transaktionen"),
        ("Die Straße nach Süden", "Eine Reise mit dem Fahrrad"),
        ("Brot backen", "Sauerteig für Anfänger"),
    ] {
        try tx.execute("INSERT INTO books (title, summary) VALUES (?, ?)",
                       [.text(title), .text(summary)])
    }
}

let searcher = SQLiteSearcher(database, index: index)
for text in ["strasse", "daten", "bank", "datenbnaken", "saurteig"] {
    let results = try await searcher.search(
        SQLiteSearchRequest(text), columns: ["title"]
    ) { row throws(SQLiteError) in try row.text(0) }
    for hit in results {
        print("\(text) → \(hit.item) (\(hit.match))")
    }
}

await database.close()
