// SPDX-License-Identifier: Apache-2.0
import DocumentStore
import JSON
import JSONPatch
import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// The consumer's own policy: schema validation, patches and all-or-nothing batches.
@Suite struct DocumentStoreTests {
    private static let first = #"{"title":"Indexes","status":"open","tags":["sqlite","json"],"price":0.10,"review":null}"#
    private static let second = #"{"title":"Joins","status":"open","tags":["sqlite"]}"#

    private func withStore(_ body: (DocumentStore, String) async throws -> Void) async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("documents.sqlite")
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: DocumentStore.migrations)
        do {
            let store = try DocumentStore(database: database)
            try await store.apply([.put(id: "a", JSON.parse(Self.first)), .put(id: "b", JSON.parse(Self.second))])
            try await body(store, path)
            await database.close()
        } catch {
            await database.close()
            throw error
        }
    }

    private func patch(_ text: String) throws -> JSONPatch { try JSONPatch(json: JSON.parse(text)) }

    @Test func `A valid document keeps its number text, and its derived tags are stored with it`() async throws {
        try await withStore { (store, _) async throws in
            #expect(try await store.text("a") == Self.first)
            #expect(try await store.document("a")?.version == 1)
            #expect(try await store.ids(tagged: "sqlite") == ["a", "b"])
            #expect(try await store.document("missing") == nil)
        }
    }

    @Test func `The schema refuses a syntactically valid document and names the places`() async throws {
        try await withStore { (store, _) async throws in
            await #expect(throws: DocumentStore.Refusal.invalid(id: "c", locations: ["/price", "/status", "/tags/1"])) {
                try await store.apply([.put(id: "c", JSON.parse(#"{"title":"C","status":"lost","tags":["x",1],"price":-0.01}"#))])
            }
            #expect(try await store.document("c") == nil)
        }
    }

    @Test func `A JSON Patch and a merge patch commit together`() async throws {
        try await withStore { (store, _) async throws in
            try await store.apply([
                .patch(id: "a", version: 1, patch(#"[{"op":"test","path":"/price","value":0.1},{"op":"add","path":"/tags/0","value":"new"}]"#)),
                .merge(id: "b", version: 1, JSONMergePatch(JSON.parse(#"{"status":"done","tags":["swift"]}"#))),
            ])
            #expect(try await store.text("a") == #"{"title":"Indexes","status":"open","tags":["new","sqlite","json"],"price":0.10,"review":null}"#)
            #expect(try await store.text("b") == #"{"title":"Joins","status":"done","tags":["swift"]}"#)
            #expect(try await store.ids(tagged: "sqlite") == ["a"])
            #expect(try await store.ids(tagged: "swift") == ["b"])
        }
    }

    @Test func `Any refusal in a batch leaves every record as it was, also after reopen`() async throws {
        try await withStore { (store, path) async throws in
            let good = DocumentStore.Change.merge(id: "a", version: 1, JSONMergePatch(try JSON.parse(#"{"tags":["gone"]}"#)))
            let cases: [(DocumentStore.Change, DocumentStore.Refusal)] = [
                (.merge(id: "b", version: 1, JSONMergePatch(try JSON.parse(#"{"title":null}"#))), .invalid(id: "b", locations: [""])),
                (.merge(id: "b", version: 7, JSONMergePatch(try JSON.parse("{}"))), .stale(id: "b")),
                (.patch(id: "missing", version: 1, try patch("[]")), .stale(id: "missing")),
                (.patch(id: "b", version: 1, try patch(#"[{"op":"replace","path":"/price","value":1}]"#)), .patchFailed(id: "b")),
                (.patch(id: "b", version: 1, try patch(#"[{"op":"test","path":"/status","value":"done"}]"#)), .patchFailed(id: "b")),
                (.patch(id: "b", version: 1, try patch(#"[{"op":"remove","path":""}]"#)), .removedRoot(id: "b")),
            ]
            for (bad, refusal) in cases {
                await #expect(throws: refusal) { try await store.apply([good, bad]) }
            }
            // An SQL error inside the batch, here a second insert of the same ID, does the same.
            await #expect(throws: SQLiteError.self) {
                try await store.apply([good, .put(id: "b", JSON.parse(Self.second))])
            }
            await store.database.close()

            let reopened = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: DocumentStore.migrations)
            let after = try DocumentStore(database: reopened)
            #expect(try await after.text("a") == Self.first)
            #expect(try await after.text("b") == Self.second)
            #expect(try await after.document("a")?.version == 1)
            #expect(try await after.ids(tagged: "gone") == [])
            #expect(try await after.ids(tagged: "sqlite") == ["a", "b"])
            await reopened.close()
        }
    }

    @Test func `SQL that bypasses the store meets the syntax check, not the schema`() async throws {
        try await withStore { (store, _) async throws in
            let insert = "INSERT INTO documents (id, version, body) VALUES (?, 1, ?)"
            await #expect(throws: SQLiteError.self) {
                try await store.database.write { (tx) throws(SQLiteError) in try tx.execute(insert, ["x", "{title:'JSON5'}"]) }
            }
            try await store.database.write { (tx) throws(SQLiteError) in try tx.execute(insert, ["x", "{}"]) }
            #expect(try await store.text("x") == "{}")
        }
    }
}
