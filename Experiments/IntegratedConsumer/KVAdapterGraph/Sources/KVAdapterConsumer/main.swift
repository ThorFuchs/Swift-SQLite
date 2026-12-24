// SPDX-License-Identifier: Apache-2.0
// I1 (#72, #69): Swift-KV's SQLite adapter next to the integrated fixture. Map changes,
// documents and the revision row commit as one transaction, roll back as one, and
// survive reopen and a backup.
import Foundation
import JSON
import KV
import KVSQLite
import SQLiteSwift

let migrations = consumerMigrations + [KVSQLiteSchema.migration(version: consumerMigrations.count + 1)]

struct State: Equatable {
    var authoritative: [String: Int64]
    var settings: [Entry]
    var drafts: [Entry]
    struct Entry: Equatable { var key: [UInt8]; var value: JSON }
}

func adapterScenario(_ checks: Checks, scratch: Scratch) async throws {
    let settings = try KVSQLiteMap(identity: KVKey("settings")), drafts = try KVSQLiteMap(identity: KVKey("drafts"))
    let composed = try KVKey("é"), decomposed = try KVKey("e\u{301}")
    let exact = try JSONParser().parse(Array(#"{"id":9007199254740993,"rate":0.10}"#.utf8))

    @Sendable func state(_ tx: SQLiteTransaction) throws -> State {
        func entries(_ map: KVSQLiteMap) throws -> [State.Entry] {
            try map.load(in: tx).entriesInUTF8Order().map { State.Entry(key: $0.key.utf8, value: $0.value) }
        }
        return State(authoritative: try authoritativeDigest(tx), settings: try entries(settings), drafts: try entries(drafts))
    }
    @Sendable func revise(_ rev: Int64, failAtEnd: Bool, _ tx: SQLiteTransaction) throws {
        try tx.execute("INSERT INTO revisions VALUES (?, ?)", [.integer(rev), .text("revision \(rev)")])
        try tx.execute("UPDATE documents SET rev = ? WHERE id = 7", [.integer(rev)])
        try settings.put(exact, for: composed, in: tx)
        try settings.put(.null, for: decomposed, in: tx)
        try drafts.put(.string("revision \(rev)"), for: composed, in: tx)
        if failAtEnd { try settings.insert(.null, for: composed, in: tx) }
    }

    let path = scratch.path("store.sqlite")
    var database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: migrations)
    try await database.write { (tx) throws(SQLiteError) in try loadSeed(makeSeed(), into: tx) }
    try await database.kvWrite { tx in try revise(2, failAtEnd: false, tx) }
    let committed = try await database.kvRead(state)
    try checks.expect(committed.settings == [.init(key: Array("e\u{301}".utf8), value: .null),
                                             .init(key: Array("é".utf8), value: exact)],
                      "both spellings of a key, a JSON null and exact numbers are stored")
    try checks.expect(committed.drafts.count == 1, "the second map is separate")

    for round in ["open", "reopened"] {
        do {
            try await database.kvWrite { tx in try revise(3, failAtEnd: true, tx) }
            try checks.expect(false, "\(round): a duplicate insert commits")
        } catch let error as KVSQLiteError {
            try checks.expect(error == .mapping(.duplicateKey), "\(round): unexpected error \(error)")
        }
        try checks.expect(try await database.kvRead(state) == committed, "\(round): a failed revision changes nothing")
        if round == "open" {
            await database.close()
            database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: migrations)
        }
    }

    let copyPath = scratch.path("backup.sqlite")
    try await database.backup(to: copyPath)
    try await database.kvWrite { tx in _ = try settings.remove(composed, in: tx) }
    let copy = try await SQLiteDatabase.open(SQLiteConfiguration(path: copyPath), migrations: migrations)
    try await copy.kvRead { tx in try KVSQLiteSchema.verify(in: tx) }
    try checks.expect(try await copy.kvRead(state) == committed, "the backup holds the recovery point")
    let now = try await database.kvRead(state)
    try checks.expect(now.settings.count == 1, "the live store moved on")
    try checks.expect(try await copy.integrityCheck().isIntact, "the backup is intact")
    await copy.close()
    await database.close()
}

let scratch = try Scratch("kv-adapter")
let checks = Checks()
var failure: (any Error)?
do { try await adapterScenario(checks, scratch: scratch) } catch { failure = error }
scratch.cleanUp()
print(failure.map { "FAIL kvsqlite-consumer: \($0)" } ?? "PASS kvsqlite-consumer: \(checks.count) checks")
exit(failure == nil ? 0 : 1)
