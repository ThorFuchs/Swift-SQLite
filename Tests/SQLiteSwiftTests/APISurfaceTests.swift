// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// Small public API that the behavioral suites don't reach on their own.
@Suite("Public API surface", .timeLimit(.minutes(2)))
struct APISurfaceTests {
    // MARK: Values and rows

    @Test("Value initializers wrap each Swift type as its SQLite kind")
    func valueInitializers() {
        #expect(SQLiteValue(42 as Int) == .integer(42))
        #expect(SQLiteValue(Int64.max) == .integer(.max))
        #expect(SQLiteValue(true) == .integer(1))
        #expect(SQLiteValue(false) == .integer(0))
        #expect(SQLiteValue(1.5) == .real(1.5))
        #expect(SQLiteValue("text") == .text("text"))
        #expect(SQLiteValue([0, 255] as [UInt8]) == .blob([0, 255]))
        #expect(SQLiteValue(nil as SQLiteValue?) == .null)
        #expect(SQLiteValue(.integer(7) as SQLiteValue?) == .integer(7))
        let literals: [SQLiteValue] = [nil, 1, 2.5, "x"]
        #expect(literals == [.null, .integer(1), .real(2.5), .text("x")])
    }

    @Test("byteCount counts what a value costs against a result budget", arguments: [
        (SQLiteValue.null, 0), (.integer(1), 8), (.real(1), 8), (.text("café"), 5), (.blob([1, 2, 3]), 3),
    ])
    func byteCount(value: SQLiteValue, bytes: Int) {
        #expect(value.byteCount == bytes)
    }

    @Test("Rows read optional values, index by position and name, and iterate")
    func rows() async throws {
        try await withDatabase { database, _ in
            let row = try #require(try await database.read { (tx) throws(SQLiteError) in
                try tx.queryOne("SELECT 'a' AS t, NULL AS nt, x'0102' AS b, NULL AS nb", [])
            })
            #expect(try row.optionalText(0) == "a")
            #expect(try row.optionalText(1) == nil)
            #expect(try row.optionalBlob(2) == [1, 2])
            #expect(try row.optionalBlob(3) == nil)
            #expect(row["b"] == .blob([1, 2]))
            #expect(row.count == 4 && Array(row).count == 4)
            #expect(code(await caught { try row.optionalText(2) }) == .typeMismatch)

            let raw = try await database.read { (tx) throws(SQLiteError) in
                try tx.queryRaw("SELECT 'x' AS t, 2 AS i", [])
            }
            let first = try #require(raw.first)
            #expect(first.count == 2 && first.startIndex == 0 && first.endIndex == 2)
            #expect(first["t"] == .text(Array("x".utf8)))
            #expect(Array(first) == [.text(Array("x".utf8)), .integer(2)])
        }
    }

    // MARK: Time

    @Test("Timestamps order by time and describe themselves")
    func timestamps() {
        let early = SQLiteTimestamp(millisecondsSince1970: 1_000)
        let late = early.advanced(by: .seconds(1))
        #expect(early < late && !(late < early))
        #expect([late, early].sorted() == [early, late])
        #expect(late.description == "2000 ms since 1970")
        #expect(late.sqliteValue == .integer(2_000))
        #expect(SQLiteSystemClock().now().millisecondsSince1970 > 1_700_000_000_000)
    }

    // MARK: Errors

    @Test("Every error has a readable description", arguments: [
        (SQLiteError.resultTooLarge(limit: 16), "result exceeds the limit of 16 bytes"),
        (.rowLimitExceeded(limit: 3), "query returned more than 3 rows"),
        (.instructionLimitExceeded(limit: 9), "operation exceeded its budget of 9 instructions"),
        (.interrupted, "operation interrupted by task cancellation"),
        (.deadlineExceeded, "operation exceeded its deadline"),
        (.closed, "database is closed"),
        (.schemaTooNew(databaseVersion: 5, supportedVersion: 3),
         "database schema version 5 is newer than supported version 3"),
        (.typeMismatch(column: 1, expected: .text, actual: .blob), "column 1 is blob, expected text"),
        (.invalidStoredValue(column: "body", reason: "not JSON"), "invalid stored value in column body: not JSON"),
        (.fileIdentityMismatch(setting: "application_id", expected: "1", actual: "2"),
         "file identity application_id is 2, expected 1"),
        (.schemaMismatch(setting: "items.name", expected: "TEXT", actual: "BLOB"), "schema items.name is BLOB, expected TEXT"),
        (.notAuthorized("PRAGMA"), "not authorized: PRAGMA"),
        (.misuse("late use"), "misuse: late use"),
    ])
    func descriptions(error: SQLiteError, text: String) {
        #expect(error.description == text)
    }

    @Test("Wrapped errors describe their cause and expose typed detail")
    func wrappedErrors() {
        let cause = SQLiteError.invalidArgument("bad")
        let migration = SQLiteError.migrationFailed(version: 2, name: "tags", underlying: cause)
        #expect(migration.description == "migration 2 (tags) failed: invalid argument: bad")
        #expect(migration.migrationVersion == 2 && migration.migrationName == "tags")
        #expect(migration.underlying == cause)
        let unknown = SQLiteError.commitOutcomeUnknown(cause)
        #expect(unknown.description == "commit outcome unknown (COMMIT reported: invalid argument: bad)")
        #expect(!unknown.isInterruption && SQLiteError.deadlineExceeded.isInterruption)
        #expect(SQLiteError.interrupted.resultCode == .interrupt)
        let tooNew = SQLiteError.schemaTooNew(databaseVersion: 5, supportedVersion: 3)
        #expect(tooNew.databaseVersion == 5 && tooNew.supportedVersion == 3)
        #expect(tooNew.limit == nil && tooNew.reason == nil && tooNew.column == nil)
        #expect(tooNew.typeMismatch == nil && tooNew.setting == nil && tooNew.details == nil)
        #expect(SQLiteResultCode(rawValue: 2067).primary == .constraint)
    }

    // MARK: Source configuration

    @Test("A source refuses paths and timeouts it can't use", arguments: [
        ("", SQLiteSourceMode.live), ("a\u{0}b", .live), (":memory:", .immutable), ("file:x.db?mode=ro", .immutable),
    ])
    func sourcePaths(path: String, mode: SQLiteSourceMode) async {
        let error = await caught { try await SQLiteSource.open(SQLiteSourceConfiguration(path: path, mode: mode)) }
        #expect(code(error) == .invalidConfiguration, "\(String(describing: error))")
    }

    @Test("A source's busy timeout must be within 0...600 seconds")
    func sourceBusyTimeout() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var configuration = SQLiteSourceConfiguration(path: directory.file("any.sqlite"), mode: .live)
        configuration.busyTimeout = .seconds(601)
        #expect(code(await caught { try await SQLiteSource.open(configuration) }) == .invalidConfiguration)
    }
}
