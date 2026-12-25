// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLiteSwift
import SQLiteSwiftModels
import SQLiteSwiftTesting
import Testing

@Suite("Foundation predicates in SQL", .timeLimit(.minutes(2)))
struct FoundationPredicateTests {
    struct Owner: Sendable, Hashable { var name: String }
    enum Level: String, Codable, Sendable { case low, high }

    struct Item: SQLiteFilterableRecord {
        var id: Int64
        var name: String
        var note: String?
        var size: Int
        var isDone: Bool
        var level: Level
        var owner: Owner

        static let idColumn = SQLiteColumn("id", \Item.id, .integer)
        static let nameColumn = SQLiteColumn("name", \Item.name, .text)
        static let noteColumn = SQLiteColumn("note", \Item.note, .optional(.text))
        static let sizeColumn = SQLiteColumn("size", \Item.size, .int)
        static let doneColumn = SQLiteColumn("done", \Item.isDone, .bool)
        static let levelColumn = SQLiteColumn("level", \Item.level, .rawValue(.text))
        static let ownerColumn = SQLiteColumn("owner", \Item.owner.name, .text)
        static let descriptor = SQLiteRecordDescriptor(
            table: "items", key: idColumn, columns: nameColumn, noteColumn, sizeColumn, doneColumn, levelColumn, ownerColumn
        ) { row throws(SQLiteError) in
            Item(id: try row.value(idColumn), name: try row.value(nameColumn), note: try row.value(noteColumn),
                 size: try row.value(sizeColumn), isDone: try row.value(doneColumn), level: try row.value(levelColumn),
                 owner: Owner(name: try row.value(ownerColumn)))
        }
        static let filterColumns: [SQLiteFilterColumn<Item>] = [
            .init(\.id, idColumn), .init(\.note, noteColumn), .init(\.size, sizeColumn), .init(\.isDone, doneColumn),
            .init(\.level, levelColumn), .init(\.owner.name, ownerColumn),
        ]
    }

    static let items: [Item] = (0..<24).map { (number: Int) -> Item in
        let notes: [String?] = [nil, "a", "b"]
        let owner = Owner(name: number < 12 ? "ada" : "bob")
        return Item(
            id: Int64(number), name: "n\(number)", note: notes[number % 3], size: number / 4,
            isDone: number % 2 == 0, level: number % 5 == 0 ? .high : .low, owner: owner)
    }

    /// Swift evaluates the same predicate; SQL must select the same rows.
    @Test("SQL selects what Swift selects")
    func agree() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(
            SQLiteConfiguration(path: directory.file("p.sqlite")),
            migrations: [SQLiteMigration(version: 1, name: "items", sql: """
                CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, note TEXT, size INTEGER NOT NULL,
                    done INTEGER NOT NULL, level TEXT NOT NULL, owner TEXT NOT NULL, revision INTEGER NOT NULL, incarnation BLOB NOT NULL)
                """)])
        _ = try await database.writeRecords(Self.items.map { .insert($0) })
        let (high, none, sizes) = (Level.high, String?.none, [1, 3, 5])
        let notes: [String?] = [nil, "b"]
        let predicates: [Predicate<Item>] = [
            #Predicate { $0.size == 3 }, #Predicate { $0.size != 3 }, #Predicate { 3 < $0.size }, #Predicate { $0.size <= 3 },
            #Predicate { 3 >= $0.size }, #Predicate { $0.size > 3 },
            #Predicate { $0.isDone }, #Predicate { !$0.isDone }, #Predicate { $0.level == high },
            #Predicate { $0.note == "a" }, #Predicate { $0.note != "a" }, #Predicate { !($0.note == "a") },
            #Predicate { !($0.note != "a") }, #Predicate { $0.note == nil }, #Predicate { $0.note != nil },
            #Predicate { $0.note == none }, #Predicate { sizes.contains($0.size) }, #Predicate { !sizes.contains($0.size) },
            #Predicate { notes.contains($0.note) }, #Predicate { !notes.contains($0.note) },
            #Predicate { $0.owner.name == "bob" && ($0.size > 4 || $0.isDone) }, #Predicate { _ in true }, #Predicate { _ in false },
        ]
        for (number, predicate) in predicates.enumerated() {
            let expected = try Self.items.filter { try predicate.evaluate($0) }.map(\.id)
            let filter = try SQLitePredicate(predicate)
            let found = try await database.read { tx throws(SQLiteError) in try tx.fetchAll(Item.self, where: filter).map(\.value.id) }
            #expect(found == expected, "predicate \(number)")
        }
        await database.close()
    }

    @Test("What has no SQL form is refused, never ignored")
    func refused() {
        let predicates: [Predicate<Item>] = [
            #Predicate { $0.name == "n1" },  // not a filter column
            #Predicate { $0.owner.name.contains("a") }, #Predicate { $0.size + 1 == 2 }, #Predicate { $0.size == $0.size },
            #Predicate { $0.isDone && $0.owner.name.isEmpty },
        ]
        for predicate in predicates {
            #expect { try SQLitePredicate(predicate) } throws: { ($0 as? SQLiteError)?.code == .invalidArgument }
        }
    }
}
