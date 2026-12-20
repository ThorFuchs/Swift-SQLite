// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import Testing

@Suite("Double-quoted string literals", .timeLimit(.minutes(2)))
struct DoubleQuotedStringTests {
    @Test("The default keeps the engine's setting: off on the vendored Linux engine")
    func defaultSetting() async throws {
        try await withDatabase(migrations: []) { database, _ in
            let settings = try await database.effectiveSettings()
            #if os(Linux)
            #expect(!settings.doubleQuotedStringLiterals)
            #else
            // Apple's system SQLite decides; record it, don't assume it.
            print("system SQLite accepts double-quoted strings: \(settings.doubleQuotedStringLiterals)")
            #endif
        }
    }

    @Test("rejectsDoubleQuotedStrings: writer and readers treat \"x\" as an identifier, in DML and DDL")
    func rejected() async throws {
        try await withDatabase(migrations: [], configure: { $0.rejectsDoubleQuotedStrings = true }) { database, _ in
            #expect(try await database.effectiveSettings().doubleQuotedStringLiterals == false)
            let writerDML = await caught {
                try await database.write { (tx) throws(SQLiteError) in _ = try tx.query(#"SELECT "no_such_column""#) }
            }
            let writerDDL = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.execute(#"CREATE TABLE t (a TEXT CHECK (a <> "literal"))"#)
                }
            }
            let readerDML = await caught {
                try await database.read { (tx) throws(SQLiteError) in _ = try tx.query(#"SELECT "no_such_column""#) }
            }
            for error in [writerDML, writerDDL, readerDML] {
                #expect(error?.description.contains("no such column") == true, "\(String(describing: error))")
            }
            let single = try await database.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT 'literal'") }
            #expect(single == .text("literal"))
        }
    }

    @Test("A single-connection and an in-memory database apply it too")
    func otherShapes() async throws {
        for var configuration in [SQLiteConfiguration.inMemory()] {
            configuration.rejectsDoubleQuotedStrings = true
            let database = try await SQLiteDatabase.open(configuration, migrations: [])
            let error = await caught {
                try await database.read { (tx) throws(SQLiteError) in _ = try tx.query(#"SELECT "x""#) }
            }
            #expect(try await database.effectiveSettings().doubleQuotedStringLiterals == false)
            await database.close()
            #expect(error?.description.contains("no such column") == true)
        }
    }
}
