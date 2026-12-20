// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift

/// A small, synthetic document corpus in the relational model (#65), meant to be
/// reused by later search, query and observation work. All data is generated here.
///
/// Authority per table:
///
/// | Table | Role | Rule |
/// | --- | --- | --- |
/// | `authors` | authoritative | written directly |
/// | `documents.body` | authoritative | JSONB, admitted only from strict RFC 8259 text |
/// | `documents.id`, `version`, `author_id` | authoritative | stable ID, optimistic version, foreign key |
/// | `documents.status` (and `title` from v2) | derived | generated columns over `body`, never written |
/// | `document_tags` | derived | rebuilt from `body -> '$.tags'` in the same transaction as every body write |
enum DocumentCorpus {
    static let migrations: [SQLiteMigration] = [
        SQLiteMigration(version: 1, name: "documents", sql: """
            CREATE TABLE authors (
                id INTEGER PRIMARY KEY,
                handle TEXT NOT NULL UNIQUE
            ) STRICT;
            CREATE TABLE documents (
                id TEXT PRIMARY KEY,
                version INTEGER NOT NULL CHECK (version >= 1),
                author_id INTEGER NOT NULL REFERENCES authors(id) ON DELETE RESTRICT,
                body BLOB NOT NULL CHECK (json_valid(body, 8)),
                status TEXT GENERATED ALWAYS AS (body ->> '$.status') VIRTUAL
            ) STRICT;
            CREATE INDEX documents_status ON documents(status);
            CREATE INDEX documents_author ON documents(author_id);
            CREATE TABLE document_tags (
                document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                tag TEXT NOT NULL,
                PRIMARY KEY (document_id, tag)
            ) STRICT, WITHOUT ROWID;
            CREATE INDEX document_tags_tag ON document_tags(tag);
            """)
    ]

    /// Version 2 adds a derived, indexed title without rewriting any document.
    static let migrationsV2: [SQLiteMigration] = migrations + [
        SQLiteMigration(version: 2, name: "document title", sql: """
            ALTER TABLE documents ADD COLUMN title TEXT GENERATED ALWAYS AS (body ->> '$.title') VIRTUAL;
            CREATE INDEX documents_title ON documents(title);
            """)
    ]

    static let authors: [(Int64, String)] = [(1, "ada"), (2, "bob"), (3, "cy")]

    static let documents: [(id: String, author: Int64, json: String)] = [
        ("doc-a", 1, #"{"title":"Indexes","status":"open","tags":["sqlite","json"],"words":120}"#),
        ("doc-b", 1, #"{"title":"Joins","status":"done","tags":["sqlite"],"words":80}"#),
        ("doc-c", 2, #"{"title":"Actors","status":"open","tags":["swift"],"words":45,"review":null}"#),
    ]

    /// Inserts the fixed authors and documents in one transaction.
    static func seed(_ tx: SQLiteTransaction) throws(SQLiteError) {
        for (id, handle) in authors {
            try tx.execute("INSERT INTO authors (id, handle) VALUES (?, ?)", [.integer(id), .text(handle)])
        }
        for document in documents {
            try insert(tx, id: document.id, author: document.author, json: document.json)
        }
    }

    /// Admits `json` only as strict RFC 8259 text (`json_valid(x, 1)`), stores it as
    /// JSONB and rebuilds the derived tags. `jsonb()` alone would also accept JSON5.
    static func insert(_ tx: SQLiteTransaction, id: String, author: Int64, json: String) throws(SQLiteError) {
        let changes = try tx.execute("""
            INSERT INTO documents (id, version, author_id, body)
            SELECT ?1, 1, ?2, jsonb(?3) WHERE json_valid(?3, 1)
            """, [.text(id), .integer(author), .text(json)])
        guard changes.changedRows == 1 else { throw .invalidArgument("document \(id) is not strict JSON") }
        try rebuildTags(tx, id: id)
    }

    /// Replaces the body if `expectedVersion` is still current. Returns whether it
    /// was; on a stale version nothing changes.
    static func replace(
        _ tx: SQLiteTransaction, id: String, expectedVersion: Int64, json: String
    ) throws(SQLiteError) -> Bool {
        guard try tx.scalar("SELECT json_valid(?, 1)", [.text(json)]) == .integer(1) else {
            throw .invalidArgument("document \(id) is not strict JSON")
        }
        let changes = try tx.execute("""
            UPDATE documents SET body = jsonb(?3), version = version + 1
            WHERE id = ?1 AND version = ?2
            """, [.text(id), .integer(expectedVersion), .text(json)])
        guard changes.changedRows == 1 else { return false }
        try rebuildTags(tx, id: id)
        return true
    }

    /// The derivation rule for `document_tags`.
    static func rebuildTags(_ tx: SQLiteTransaction, id: String) throws(SQLiteError) {
        try tx.execute("DELETE FROM document_tags WHERE document_id = ?", [.text(id)])
        try tx.execute("""
            INSERT INTO document_tags (document_id, tag)
            SELECT d.id, t.value FROM documents d, json_each(d.body, '$.tags') t
            WHERE d.id = ? AND t.type = 'text'
            """, [.text(id)])
    }

    /// Rows where the derived tags disagree with the authoritative bodies; empty
    /// when the derivation rule held.
    static let tagDrift = """
        SELECT d.id, t.value FROM documents d, json_each(d.body, '$.tags') t
        WHERE t.type = 'text' AND NOT EXISTS (
            SELECT 1 FROM document_tags g WHERE g.document_id = d.id AND g.tag = t.value)
        UNION ALL
        SELECT g.document_id, g.tag FROM document_tags g
        WHERE NOT EXISTS (
            SELECT 1 FROM documents d, json_each(d.body, '$.tags') t
            WHERE d.id = g.document_id AND t.value = g.tag)
        """
}
