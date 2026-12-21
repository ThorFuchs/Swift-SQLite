// SPDX-License-Identifier: Apache-2.0
import Foundation
import JSON
import SQLiteSwift
import SQLiteSwiftJSON
import SQLiteSwiftModels
import Testing

struct Order: Codable, Sendable, Equatable {
    var id: Int64
    var price: Decimal
    var link: URL
    var quantity: Int
    var weight: Double
    var note: String?
}

struct Entry: SQLiteRecord {
    var id: String
    var payload: JSON
    var signed: JSON
    var order: Order

    static let idColumn = SQLiteColumn("id", \Entry.id, .text)
    static let payloadColumn = SQLiteColumn("payload", \Entry.payload, .jsonText)
    static let signedColumn = SQLiteColumn("signed", \Entry.signed, .canonicalJSON)
    static let orderColumn = SQLiteColumn("order_json", \Entry.order, .json(Order.self))
    static let descriptor = SQLiteRecordDescriptor(table: "entries", key: idColumn, columns: payloadColumn, signedColumn, orderColumn) {
        row throws(SQLiteError) in
        Entry(id: try row.value(idColumn), payload: try row.value(payloadColumn), signed: try row.value(signedColumn),
              order: try row.value(orderColumn))
    }
}

/// Graphs C and D: the codecs with Swift-JSON 2.x and 1.x.
@Suite struct CodecTests {
    static let migrations = [SQLiteMigration(version: 1, name: "entries", sql: """
        CREATE TABLE entries (id TEXT PRIMARY KEY, payload, signed, order_json, revision INTEGER NOT NULL, incarnation BLOB NOT NULL)
        """)]
    static let payload = "{\"n\":9007199254740993,\"p\":0.10,\"caf\u{E9}\":1,\"cafe\u{301}\":2,\"none\":null,\"empty\":\"\",\"no\":false}"
    static func entry() throws -> Entry {
        Entry(id: "e1", payload: try JSON.parse(payload), signed: try JSON.parse(#"{"b":0.10,"a":[null,false,""]}"#),
              order: Order(id: 9_007_199_254_740_993, price: Decimal(string: "12345678901234567890.123456789")!,
                           link: URL(string: "https://example.com/a?b=c")!, quantity: 100, weight: 2, note: nil))
    }

    static func write(_ path: String) async throws {
        let database = try await SQLiteDatabase.open(.init(path: path), migrations: migrations)
        let entry = try entry()
        try await database.write { (tx) throws(SQLiteError) in _ = try tx.insert(entry) }
        await database.close()
    }

    static func check(_ path: String) async throws {
        let database = try await SQLiteDatabase.open(.init(path: path), migrations: migrations)
        let (entry, raw) = try await database.read { (tx) throws(SQLiteError) in
            (try tx.fetch(Entry.self, id: "e1")?.value, try tx.queryRaw("SELECT payload, signed FROM entries", []).first?.values)
        }
        await database.close()
        #expect(entry == (try Self.entry()))
        #expect(raw == [.text(Array(payload.utf8)), .blob(Array(#"{"a":[null,false,""],"b":0.1}"#.utf8))])
    }

    @Test("Records return exactly after close and reopen")
    func roundTrip() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "codec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "codec.sqlite").path
        try await Self.write(path)
        try await Self.check(path)
    }

    /// `run.sh` lets graph D write this file with Swift-JSON 1.x and graph C read it with 2.x.
    @Test("Handover: write", .enabled(if: ProcessInfo.processInfo.environment["HANDOVER_WRITE"] != nil))
    func handoverWrite() async throws { try await Self.write(ProcessInfo.processInfo.environment["HANDOVER_WRITE"]!) }

    @Test("Handover: read", .enabled(if: ProcessInfo.processInfo.environment["HANDOVER_READ"] != nil))
    func handoverRead() async throws { try await Self.check(ProcessInfo.processInfo.environment["HANDOVER_READ"]!) }
}
