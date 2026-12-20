// SPDX-License-Identifier: Apache-2.0

#if SwiftJSON
import JSON
import SQLiteSwift
import SQLiteSwiftJSON
import SQLiteSwiftModels
import Testing

/// D1 (#65): where SQLite's native JSON and JSONB meet the exact Swift-JSON
/// contracts. JSONB stays internal to SQLite; `.jsonText` and `.canonicalJSON` are
/// separate contracts, and crossing between them is always an explicit step.
@Suite("JSON representations: JSONB, exact text, canonical bytes (trait SwiftJSON)")
struct JSONRepresentationTests {
    private func withDatabase<T: Sendable>(
        _ body: @escaping @Sendable (SQLiteTransaction) throws(SQLiteError) -> T
    ) async throws -> T {
        let database = try await SQLiteDatabase.open(.inMemory(), migrations: [])
        do {
            let result = try await database.read(body)
            await database.close()
            return result
        } catch {
            await database.close()
            throw error
        }
    }

    private static func failure(_ operation: () throws(SQLiteError) -> Void) -> SQLiteError? {
        do throws(SQLiteError) {
            try operation()
            return nil
        } catch { return error }
    }

    /// Bytes of an SQL result as a raw value.
    private static func raw(_ tx: SQLiteTransaction, _ sql: String, _ bindings: [SQLiteRawValue]) throws(SQLiteError) -> SQLiteRawValue {
        try tx.queryRaw(sql, bindings).first?.values.first ?? .null
    }

    @Test("A JSONB BLOB is refused by .jsonText; json() is the explicit conversion")
    func jsonbIntoText() async throws {
        let text = #"{"status":"open","n":9007199254740993,"price":0.10,"tags":["a","b"]}"#
        let (blob, converted) = try await withDatabase { (tx) throws(SQLiteError) in
            (try Self.raw(tx, "SELECT jsonb(?)", [.text(Array(text.utf8))]),
             try Self.raw(tx, "SELECT json(jsonb(?))", [.text(Array(text.utf8))]))
        }
        guard case .blob = blob else { Issue.record("jsonb() returned \(blob.kind)"); return }
        let refused = Self.failure { () throws(SQLiteError) in _ = try SQLiteCodec<JSON>.jsonText.decode(blob, column: "body") }
        #expect(refused?.code == .invalidStoredValue)
        #expect(refused?.description.contains("JSONB") == true)
        let value = try SQLiteCodec<JSON>.jsonText.decode(converted, column: "body")
        #expect(value == (try JSON.parse(text)))
        #expect(converted == .text(Array(text.utf8)))   // number spellings survive JSONB
    }

    @Test("Exact text → JSONB → json() keeps every number the codec wrote")
    func exactNumbersThroughJSONB() async throws {
        let value = try JSON.parse(#"{"big":18446744073709551616,"exact":9007199254740993,"dec":0.10,"exp":1.5E3,"neg":-0}"#)
        let encoded = try SQLiteCodec<JSON>.jsonText.encode(value)
        let (back, scalar) = try await withDatabase { (tx) throws(SQLiteError) in
            (try Self.raw(tx, "SELECT json(jsonb(?))", [encoded]),
             try tx.queryOne("SELECT ? ->> '$.big', ? ->> '$.dec'", [SQLiteValue.text(String(decoding: Self.bytes(encoded), as: UTF8.self)),
                                                                      .text(String(decoding: Self.bytes(encoded), as: UTF8.self))]))
        }
        #expect(back == encoded)
        #expect(try SQLiteCodec<JSON>.jsonText.decode(back, column: "body") == value)
        // SQL scalar extraction is narrower: both become binary64 REALs.
        #expect(scalar?.values == [.real(18446744073709551616.0), .real(0.1)])
    }

    @Test("Canonical bytes are text in a BLOB, not JSONB; SQLite reads them as JSON text")
    func canonicalBytesInSQL() async throws {
        let value = try JSON.parse(#"{"b":[1,2],"a":"\u00e9"}"#)
        let canonical = try SQLiteCodec<JSON>.canonicalJSON.encode(value)
        let (asText, direct) = try await withDatabase { (tx) throws(SQLiteError) in
            (try tx.queryRaw("SELECT CAST(? AS TEXT) ->> '$.a'", [canonical]).first?.values ?? [],
             try tx.queryRaw("SELECT ? ->> '$.a', json_valid(?, 8), json_valid(?, 4)", [canonical, canonical, canonical])
                .first?.values ?? [])
        }
        let e = SQLiteRawValue.text(Array("é".utf8))
        #expect(Self.bytes(canonical) == Array(#"{"a":"é","b":[1,2]}"#.utf8))
        #expect(asText == [e])
        // Passed as a BLOB, the bytes are not JSONB (json_valid flags 8 and 4 say 0);
        // SQLite still reads them as JSON text. A JSONB CHECK on such a column would
        // refuse canonical bytes, so canonical columns must not declare one.
        #expect(direct == [e, .integer(0), .integer(0)])
    }

    @Test("Admission differs: SQLite accepts duplicates and JSON5 that Swift-JSON refuses")
    func admissionDiffers() async throws {
        let duplicate = #"{"a":1,"a":2}"#
        let json5 = "{a:1,}"
        let verdicts = try await withDatabase { (tx) throws(SQLiteError) in
            (try tx.scalar("SELECT json_valid(?, 1)", [.text(duplicate)]),
             try tx.scalar("SELECT json(jsonb(?))", [.text(json5)]))
        }
        #expect(verdicts.0 == .integer(1))
        #expect(verdicts.1 == .text(#"{"a":1}"#))
        let codec = SQLiteCodec<JSON>.jsonText
        for text in [duplicate, json5] {
            let refused = Self.failure { () throws(SQLiteError) in _ = try codec.decode(.text(Array(text.utf8)), column: "body") }
            #expect(refused?.code == .invalidStoredValue, "\(text)")
        }
    }

    @Test("Member names: SQLite compares bytes; the exact text keeps NFC and NFD apart")
    func unicodeNames() async throws {
        let nfc = "{\"caf\u{E9}\":1}", nfd = "{\"cafe\u{301}\":1}"
        let codec = SQLiteCodec<JSON>.jsonText
        let a = try codec.decode(.text(Array(nfc.utf8)), column: "body")
        let b = try codec.decode(.text(Array(nfd.utf8)), column: "body")
        // Re-encoding never normalizes: the stored bytes stay distinct.
        #expect(Self.bytes(try codec.encode(a)) == Array(nfc.utf8))
        #expect(Self.bytes(try codec.encode(b)) == Array(nfd.utf8))
        let same = try await withDatabase { (tx) throws(SQLiteError) in
            try tx.scalar("SELECT ? ->> ? IS NOT NULL", [.text(nfd), .text("$.\"caf\u{E9}\"")])
        }
        #expect(same == .integer(0))
        #expect(a != b)   // Swift-JSON compares names by scalars, like SQLite
    }

    private static func bytes(_ value: SQLiteRawValue) -> [UInt8] {
        switch value {
        case .text(let b), .blob(let b): b
        default: []
        }
    }
}

#endif
