// SPDX-License-Identifier: Apache-2.0
// Creates two documents, patches them, and shows that a refused batch changes nothing.
import DocumentStore
import Foundation
import JSON
import JSONPatch
import SQLiteSwift

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("documents-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }

let database = try await SQLiteDatabase.open(
    SQLiteConfiguration(path: directory.appendingPathComponent("documents.sqlite").path),
    migrations: DocumentStore.migrations)
let store = try DocumentStore(database: database)

try await store.apply([
    .put(id: "a", JSON.parse(#"{"title":"Indexes","status":"open","tags":["sqlite"],"price":0.10}"#)),
    .put(id: "b", JSON.parse(#"{"title":"Joins","status":"open","tags":["sqlite"]}"#)),
])
try await store.apply([
    .patch(id: "a", version: 1, JSONPatch(json: JSON.parse(#"[{"op":"add","path":"/tags/0","value":"json"}]"#))),
    .merge(id: "b", version: 1, JSONMergePatch(JSON.parse(#"{"status":"done"}"#))),
])
print("a:", try await store.text("a") ?? "missing")
print("b:", try await store.text("b") ?? "missing")
print("tagged sqlite:", try await store.ids(tagged: "sqlite"))

do {
    try await store.apply([
        .merge(id: "a", version: 2, JSONMergePatch(JSON.parse(#"{"status":"done"}"#))),
        .merge(id: "b", version: 2, JSONMergePatch(JSON.parse(#"{"title":"","price":-1}"#))),
    ])
} catch let refusal as DocumentStore.Refusal {
    print("refused:", refusal)
}
print("a after the refused batch:", try await store.text("a") ?? "missing")
await database.close()
