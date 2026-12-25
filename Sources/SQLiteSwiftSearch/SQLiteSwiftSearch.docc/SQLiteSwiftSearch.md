# ``SQLiteSwiftSearch``

Full-text search that forgives typing errors and different spellings.

## Overview

FTS5 finds a word only as it is written. This module compares each search word with the
words in the index and searches for the similar ones too. It works with an existing FTS5
table: nothing is stored twice and the index doesn't change.

```swift
// Once, in a write or a migration:
try tx.createSearchVocabulary("notes_words", for: "notes_fts")

// Keep the vocabulary and read it again from time to time:
let vocabulary = try await database.read { tx throws(SQLiteError) in
    try tx.searchVocabulary(from: "notes_words", folding: .german)
}

// Finds "Datenbank" and "Müller":
let query = SearchQuery("datenbnak mueller", vocabulary: vocabulary)
let hits = try await database.read { tx throws(SQLiteError) in
    try tx.search("notes_fts", for: query)
}
```

Rows with the words as typed, or in another spelling, come first. Rows found by correcting
an error follow and have ``SQLiteSearchHit/isCorrected`` set.

### Limits

- Use the `unicode61` or `ascii` tokenizer. A `trigram` index has no words to compare with,
  and `porter` lists stems, so corrections are less reliable.
- Parts of a word are not found: `verbindung` doesn't find `Datenbankverbindung`. FTS5's
  `trigram` tokenizer does that, in a second index.
- The vocabulary is held in memory and each search word is compared with all words of
  similar length.

## Topics

### Searching

- ``SearchQuery``
- ``SQLiteSearchHit``

### Finding similar words

- ``SearchVocabulary``
- ``SearchTermMatch``
- ``SearchTypoTolerance``
- ``SearchFolding``
