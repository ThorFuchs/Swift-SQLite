// SPDX-License-Identifier: Apache-2.0
import JSON
import JSONPatch
import JSONSchema
import SQLiteSwift
import SQLiteSwiftJSON
import SQLiteSwiftModels

/// A document store that belongs to this consumer, not to Swift-SQLite.
///
/// | Data | Role |
/// | --- | --- |
/// | `documents.body` | authoritative: exact JSON text, written only after the schema accepted it |
/// | `documents.id`, `version` | authoritative: stable ID, checked on every change |
/// | `documents.status` | derived: a generated, indexed column over `body` |
/// | `document_tags` | derived: rebuilt in the transaction that writes `body` |
///
/// SQLite's `CHECK` guards the syntax for every writer. The JSON Schema guards the shape
/// for writers that use this type; SQL that bypasses it isn't validated.
public struct DocumentStore: Sendable {
    public static let migrations = [
        SQLiteMigration(version: 1, name: "documents", sql: """
            CREATE TABLE documents (
                id TEXT PRIMARY KEY,
                version INTEGER NOT NULL CHECK (version >= 1),
                body TEXT NOT NULL CHECK (json_valid(body, 1)),
                status TEXT GENERATED ALWAYS AS (body ->> '$.status') VIRTUAL
            ) STRICT;
            CREATE INDEX documents_status ON documents(status);
            CREATE TABLE document_tags (
                document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                tag TEXT NOT NULL,
                PRIMARY KEY (document_id, tag)
            ) STRICT, WITHOUT ROWID;
            """)
    ]

    /// The shape this application accepts. JSON Schema 2020-12.
    public static let schema = #"""
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "type": "object",
          "required": ["title", "status", "tags"],
          "properties": {
            "title": {"type": "string", "minLength": 1},
            "status": {"enum": ["open", "done"]},
            "tags": {"type": "array", "items": {"type": "string"}, "uniqueItems": true},
            "price": {"type": "number", "minimum": 0},
            "review": {"type": ["string", "null"]}
          }
        }
        """#

    public enum Change: Sendable {
        case put(id: String, JSON)
        case patch(id: String, version: Int64, JSONPatch)
        case merge(id: String, version: Int64, JSONMergePatch)
    }

    /// Why a batch was refused. Nothing of the batch is stored in any of these cases.
    public enum Refusal: Error, Sendable, Equatable {
        /// The schema refused the result; `locations` are JSON Pointers into it.
        case invalid(id: String, locations: [String])
        /// The document doesn't exist or has another version.
        case stale(id: String)
        /// The patch itself failed, for example a missing target or a failed `test`.
        case patchFailed(id: String)
        /// The patch removed the whole document, which this store doesn't treat as a delete.
        case removedRoot(id: String)
    }

    public let database: SQLiteDatabase
    private let plan: CompiledJSONSchema

    public init(database: SQLiteDatabase) throws {
        self.database = database
        plan = try JSONSchemaCompiler().compile(JSONSchemaDocument(JSON.parse(Self.schema)))
    }

    /// Applies every change in one transaction, or none of them.
    public func apply(_ changes: [Change]) async throws {
        let plan = plan
        let refusal = try await database.writeOrRollback { (tx) throws(SQLiteError) -> SQLiteTransactionOutcome<Refusal?> in
            for change in changes {
                if let refusal = try Self.apply(change, plan: plan, in: tx) { return .rollback(refusal) }
            }
            return .commit(nil)
        }
        if let refusal { throw refusal }
    }

    /// The document and its version, or `nil` if there is no such record.
    public func document(_ id: String) async throws -> (version: Int64, body: JSON)? {
        try await database.read { (tx) throws(SQLiteError) in try Self.load(id, in: tx) }
    }

    /// The document's stored text.
    public func text(_ id: String) async throws -> String? {
        let row = try await database.read { (tx) throws(SQLiteError) in
            try tx.queryOne("SELECT body FROM documents WHERE id = ?", [.text(id)])
        }
        return try row?.text(0)
    }

    public func ids(tagged tag: String) async throws -> [String] {
        try await database.read { (tx) throws(SQLiteError) -> [String] in
            var ids: [String] = []
            for row in try tx.query("SELECT document_id FROM document_tags WHERE tag = ? ORDER BY document_id", [.text(tag)]) {
                ids.append(try row.text(0))
            }
            return ids
        }
    }

    // MARK: Inside the transaction

    private static func apply(
        _ change: Change, plan: CompiledJSONSchema, in tx: SQLiteTransaction
    ) throws(SQLiteError) -> Refusal? {
        let id: String, expected: Int64?, body: JSON
        switch change {
        case .put(let target, let value):
            (id, expected, body) = (target, nil, value)
        case .patch(let target, let version, let patch):
            guard let current = try load(target, in: tx), current.version == version else { return .stale(id: target) }
            guard let result = try? patch.applying(to: current.body) else { return .patchFailed(id: target) }
            guard case .document(let value) = result else { return .removedRoot(id: target) }
            (id, expected, body) = (target, version, value)
        case .merge(let target, let version, let patch):
            guard let current = try load(target, in: tx), current.version == version else { return .stale(id: target) }
            guard let value = try? patch.applying(to: current.body) else { return .patchFailed(id: target) }
            (id, expected, body) = (target, version, value)
        }

        // A false verdict is a refusal. An evaluation that couldn't finish is an error.
        let verdict: JSONValidationResult
        do {
            verdict = try plan.validate(body)
        } catch {
            throw .invalidArgument("document \(id) could not be validated: \(error)")
        }
        guard verdict.isValid else {
            return .invalid(id: id, locations: Set(verdict.issues.map(\.instanceLocation.string)).sorted())
        }

        guard case .text(let bytes) = try SQLiteCodec<JSON>.jsonText.encode(body) else {
            throw .invalidArgument("the JSON text codec wrote no text")
        }
        let text = SQLiteValue.text(String(decoding: bytes, as: UTF8.self))
        if let expected {
            let changes = try tx.execute(
                "UPDATE documents SET body = ?, version = version + 1 WHERE id = ? AND version = ?",
                [text, .text(id), .integer(expected)])
            guard changes.changedRows == 1 else { return .stale(id: id) }
        } else {
            try tx.execute("INSERT INTO documents (id, version, body) VALUES (?, 1, ?)", [.text(id), text])
        }
        try tx.execute("DELETE FROM document_tags WHERE document_id = ?", [.text(id)])
        try tx.execute("""
            INSERT INTO document_tags (document_id, tag)
            SELECT d.id, t.value FROM documents d, json_each(d.body, '$.tags') t WHERE d.id = ?
            """, [.text(id)])
        return nil
    }

    private static func load(_ id: String, in tx: SQLiteTransaction) throws(SQLiteError) -> (version: Int64, body: JSON)? {
        guard let row = try tx.queryOne("SELECT version, body FROM documents WHERE id = ?", [.text(id)]) else { return nil }
        let body = try SQLiteCodec<JSON>.jsonText.decode(.text(Array(try row.text(1).utf8)), column: "body")
        return (try row.integer(0), body)
    }
}
