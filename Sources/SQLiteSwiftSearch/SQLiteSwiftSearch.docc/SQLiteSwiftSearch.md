# ``SQLiteSwiftSearch``

One search over words, parts of words, typing errors and meaning, with typed filters.

## Overview

Describe the index, create it in a migration, and keep one ``SQLiteSearcher`` for it:

```swift
let articles = SQLiteSearchIndex(
    "articles_search", table: "articles",
    fields: [SQLiteSearchField("title", weight: 5), "body"], folding: .german)

let database = try await SQLiteDatabase.open(configuration, migrations: [
    // … the migration that creates the table "articles"
    SQLiteMigration(version: 2, name: "search") { tx throws(SQLiteError) in
        try tx.createSearchIndex(articles)
    },
])

let searcher = SQLiteSearcher(database, index: articles)
let results = try await searcher.search("datenbnak mueller", as: Article.self)
for hit in results { print(hit.item.title, hit.match) }
```

The search text may be anything a person types. Every word must occur in a row, in one of
these ways, closest first:

| ``SQLiteSearchHit/Match`` | `Datenbank` is found by |
| --- | --- |
| `word` | `datenbank`; other spellings count too, such as `Strasse` for `Straße` |
| `beginning` | `daten` |
| `part` | `bank` |
| `corrected` | `datenbnak` |
| `meaning` | an embedding that is close to the row's |

Triggers keep the index current in the transaction of each write. The words of the index
are held in memory, and similar words are found there; no second index is needed for parts
of words. ``SQLiteSearcher/prepare()`` reads them ahead of the first search.

### Filter

A filter applies before the limit, so a page is full whenever enough rows match. Records
that conform to `SQLiteFilterableRecord` are filtered with Foundation's `#Predicate`:

```swift
let recent = try await searcher.search(
    "database", as: Article.self,
    where: #Predicate { $0.status == "published" && $0.year >= 2025 })
```

`SQLitePredicate` reaches every column, and values inside JSON documents:

```swift
var request: SQLiteSearchRequest = "database"
request.filter = .and([
    .equals("frontmatter", path: "$.lang", "en"),
    .missing("frontmatter", path: "$.draft"),
])
let entries = try await searcher.search(request, columns: ["slug", "title"]) { row throws(SQLiteError) in
    Entry(slug: try row.text(0), title: try row.text(1))
}
```

### Search while a person types

Call ``SQLiteSearcher/prepare()`` when the search field appears, and cancel the previous
search when the text changes. In SwiftUI, `task(id:)` does that:

```swift
.task(id: text) {
    var request = SQLiteSearchRequest(text)
    request.snippetLength = 12
    request.suggestionLimit = 5
    if let results = try? await searcher.search(request, as: Article.self) { self.results = results }
}
```

``SQLiteSearchResults/suggestions`` correct the text or complete its last word. They come
from the whole index and don't know the filter, so don't offer them where a word could
reveal rows a person must not see. ``SQLiteSearchHit/snippet`` shows where a hit matches.

### Search by meaning

With the package trait `SQLiteVector`, give the index a
``SQLiteSearchIndex/vectorColumn`` and a request an ``SQLiteSearchRequest/embedding``. The
order of the text matches and the order by distance are combined by reciprocal rank
fusion: a row that both lists rank high comes first. Your app creates the embeddings.

### Limits

- The source table needs an `INTEGER PRIMARY KEY`. Other keys can stay as `UNIQUE` columns.
- `INSERT OR REPLACE` removes rows without running triggers. Use `INSERT … ON CONFLICT DO
  UPDATE`, or call `rebuildSearchIndex(_:)` afterwards.
- Up to five corrections, and the 100 most frequent longer words of each kind, stand in for
  one search word. Two errors in a short word are mostly not found.
- Words are split at spaces and punctuation. A phrase in a script written without spaces is
  one word, which its parts still find.
- Word forms are not reduced to a stem: `went` doesn't find `go`.
- Memory grows with the number of different words, not with the number of rows. For 30,000
  texts with 103,000 different words, reading the words took 0.2 s and a search typically
  1 to 4 ms (release build, Linux, 4 cores).

## Topics

### Creating an index

- ``SQLiteSearchIndex``
- ``SQLiteSearchField``
- ``SQLiteSearchFolding``

### Searching

- ``SQLiteSearcher``
- ``SQLiteSearchRequest``
- ``SQLiteSearchTypoTolerance``

### Reading results

- ``SQLiteSearchResults``
- ``SQLiteSearchHit``
- ``SQLiteSearchSnippet``
- ``SQLiteSearchSuggestion``
