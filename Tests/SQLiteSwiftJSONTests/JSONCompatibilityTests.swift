// SPDX-License-Identifier: Apache-2.0

#if SwiftJSON
import Foundation
import JSON
import SQLiteSwift
import SQLiteSwiftJSON
import SQLiteSwiftModels
import SQLiteSwiftTesting
import Testing

/// Data that has to survive Swift-JSON 1.x and 2.x alike (#89). The suite runs unchanged
/// against both majors (Experiments/SwiftJSONCompatibility/run.sh); the few places where
/// they differ on purpose ask `writesPlainNumbers`.
@Suite("Swift-JSON 1.x and 2.x: stored data stays intact (trait SwiftJSON)")
struct JSONCompatibilityTests {
    struct Order: Codable, Sendable, Equatable {
        var price: Decimal
        var link: URL
        var rates: [String: Decimal]
        var history: [Line]
        var note: JSON
        struct Line: Codable, Sendable, Equatable { var amount: Decimal?, source: URL? }
    }

    /// Text that Swift-SQLite 1.7.0 with Swift-JSON 1.14.1 stored for `order`.
    static let storedBy1x =
        #"{"price":{"exponent":-9,"length":6,"isNegative":false,"isCompact":true,"mantissa":[33045,28217,51633,1811e1,6962,10212,0,0]},"#
        + #""link":{"relative":"https://example.com/a?b=c"},"#
        + #""rates":{"x":{"exponent":-1,"length":1,"isNegative":false,"isCompact":true,"mantissa":[1,0,0,0,0,0,0,0]}},"#
        + #""history":[{"amount":{"exponent":0,"length":1,"isNegative":true,"isCompact":true,"mantissa":[7,0,0,0,0,0,0,0]}},"#
        + #"{"source":{"base":{"relative":"https://example.com/docs/"},"relative":"page"}}],"#
        + #""note":{"relative":"not a URL"}}"#

    static let order = Order(
        price: Decimal(string: "12345678901234567890.123456789")!,
        link: URL(string: "https://example.com/a?b=c")!,
        rates: ["x": Decimal(string: "0.1")!],
        history: [.init(amount: -7, source: nil), .init(amount: nil, source: URL(string: "page", relativeTo: URL(string: "https://example.com/docs/")!))],
        note: .object(try! JSONObject(members: [JSONMember("relative", value: .string("not a URL"))])))

    /// Swift-JSON 2.x writes 100 as `100`, 1.x as `1e2`.
    static let writesPlainNumbers = (try? SQLiteCodec<[Int]>.json([Int].self).encode([100])) == .text(Array("[100]".utf8))

    private static func text(_ string: String) -> SQLiteRawValue { .text(Array(string.utf8)) }

    private static func refusal<T>(_ codec: SQLiteCodec<T>, _ stored: SQLiteRawValue) -> SQLiteError? {
        do throws(SQLiteError) {
            _ = try codec.decode(stored, column: "body")
            return nil
        } catch { return error }
    }

    // MARK: Typed values stored by 1.x

    @Test("Decimal and URL stored by 1.x read back exactly; an equal-looking object of the app is untouched")
    func structuralValues() throws {
        let codec = SQLiteCodec<Order>.json(Order.self)
        #expect(try codec.decode(Self.text(Self.storedBy1x), column: "body") == Self.order)
        // Written again, everything returns. 2.x keeps a URL with a base as its absolute URL.
        var again = try codec.decode(codec.encode(Self.order), column: "body")
        #expect(again.history[1].source?.absoluteString == "https://example.com/docs/page")
        again.history[1].source = Self.order.history[1].source
        #expect(again == Self.order)
    }

    @Test("A bare Decimal or URL column, and Decimal at its precision limit")
    func bareValues() throws {
        let decimals = SQLiteCodec<Decimal>.json(Decimal.self)
        let tenth = #"{"exponent":-1,"length":1,"isNegative":false,"isCompact":true,"mantissa":[1,0,0,0,0,0,0,0]}"#
        #expect(try decimals.decode(Self.text(tenth), column: "body") == Decimal(string: "0.1"))
        let nan = #"{"exponent":0,"length":0,"isNegative":true,"isCompact":true,"mantissa":[0,0,0,0,0,0,0,0]}"#
        #expect(try decimals.decode(Self.text(nan), column: "body").isNaN)
        let urls = SQLiteCodec<URL>.json(URL.self)
        #expect(try urls.decode(Self.text(#"{"relative":"https://example.com"}"#), column: "body") == URL(string: "https://example.com"))
        for digits in ["99999999999999999999999999999999999999", "-0.00000000000000000000000000000000000001", "0"] {
            let value = try #require(Decimal(string: digits))
            #expect(try decimals.decode(decimals.encode(value), column: "body") == value, "\(digits)")
        }
        #expect(try decimals.decode(decimals.encode(.greatestFiniteMagnitude), column: "body") == .greatestFiniteMagnitude)
    }

    @Test("Objects that aren't exactly the 1.x form are refused, naming the column")
    func notStructural() {
        let decimals = SQLiteCodec<Decimal>.json(Decimal.self), urls = SQLiteCodec<URL>.json(URL.self)
        for text in [
            "{}", #"{"exponent":-1}"#, #""0.1""#, "null",
            #"{"exponent":-1,"length":1,"isNegative":false,"isCompact":true,"mantissa":[1]}"#,
        ] {
            #expect(Self.refusal(decimals, Self.text(text))?.code == .invalidStoredValue, "\(text)")
        }
        for text in ["{}", #"{"relative":1}"#, #"{"base":{},"relative":"a"}"#, "7", "null"] {
            let error = Self.refusal(urls, Self.text(text))
            #expect(error?.code == .invalidStoredValue && error?.column == "body", "\(text)")
        }
    }

    @Test("Many 1.x values in one document")
    func manyStructuralValues() throws {
        let one = #"{"exponent":-1,"length":1,"isNegative":false,"isCompact":true,"mantissa":[1,0,0,0,0,0,0,0]}"#
        let text = "[" + Array(repeating: one, count: 5000).joined(separator: ",") + "]"
        let read = try SQLiteCodec<[Decimal]>.json([Decimal].self).decode(Self.text(text), column: "body")
        #expect(read == Array(repeating: Decimal(string: "0.1")!, count: 5000))
    }

    /// Every way a `Codable` type can reach a nested value.
    struct Shapes: Codable, Sendable, Equatable {
        enum Kind: Codable, Sendable, Equatable { case price(Decimal), page(link: URL), payload(JSON) }
        struct Manual: Codable, Sendable, Equatable {
            var amounts: [Decimal], bare: Decimal, count: Int
            enum Outer: String, CodingKey { case nested }
            enum Inner: String, CodingKey { case amounts, bare, count }
            init(amounts: [Decimal], bare: Decimal, count: Int) { (self.amounts, self.bare, self.count) = (amounts, bare, count) }
            init(from decoder: any Decoder) throws {
                let inner = try decoder.container(keyedBy: Outer.self).nestedContainer(keyedBy: Inner.self, forKey: .nested)
                var list = try inner.nestedUnkeyedContainer(forKey: .amounts)
                amounts = []
                while !list.isAtEnd { amounts.append(try list.decode(Decimal.self)) }
                bare = try inner.superDecoder(forKey: .bare).singleValueContainer().decode(Decimal.self)
                count = try inner.decode(Int.self, forKey: .count)
            }
            func encode(to encoder: any Encoder) throws {
                var outer = encoder.container(keyedBy: Outer.self)
                var inner = outer.nestedContainer(keyedBy: Inner.self, forKey: .nested)
                try inner.encode(amounts, forKey: .amounts)
                try inner.encode(bare, forKey: .bare)
                try inner.encode(count, forKey: .count)
            }
        }
        var kinds: [Kind], manual: Manual, optional: [Decimal?], byNumber: [Int: Decimal]
        var data: Data, date: Date, flag: Bool, small: UInt8, half: Double
    }

    @Test("1.x values inside enums, nested containers, optionals and number-keyed dictionaries")
    func everyContainer() throws {
        let one = #"{"exponent":0,"length":1,"isNegative":false,"isCompact":true,"mantissa":[1,0,0,0,0,0,0,0]}"#
        let link = #"{"relative":"https://example.com"}"#
        let text = #"{"kinds":[{"price":{"_0":\#(one)}},{"page":{"link":\#(link)}},{"payload":{"_0":\#(one)}}],"#
            + #""manual":{"nested":{"amounts":[\#(one),\#(one)],"bare":\#(one),"count":3}},"#
            + #""optional":[null,\#(one)],"byNumber":{"7":\#(one)},"data":"AQL/","date":0.5,"flag":false,"small":255,"half":5e-1}"#
        let read = try SQLiteCodec<Shapes>.json(Shapes.self).decode(Self.text(text), column: "body")
        #expect(read == Shapes(
            kinds: [.price(1), .page(link: URL(string: "https://example.com")!), .payload(try JSON.parse(one))],
            manual: .init(amounts: [1, 1], bare: 1, count: 3), optional: [nil, 1], byNumber: [7: 1],
            data: Data([1, 2, 255]), date: Date(timeIntervalSinceReferenceDate: 0.5), flag: false, small: 255, half: 0.5))
    }

    @Test("A dictionary with two look-alike names is refused, not shortened")
    func lookAlikeDictionaryKeys() {
        let one = #"{"exponent":0,"length":1,"isNegative":false,"isCompact":true,"mantissa":[1,0,0,0,0,0,0,0]}"#
        let codec = SQLiteCodec<[String: Decimal]>.json([String: Decimal].self)
        for value in [one, "1"] {
            #expect(Self.refusal(codec, Self.text("{\"\u{E9}\":\(value),\"e\u{301}\":\(value)}"))?.code == .invalidStoredValue)
        }
    }

    @Test("Numbers in either major's spelling decode to the same Codable value")
    func numberSpellings() throws {
        let codec = SQLiteCodec<Settings>.json(Settings.self)
        let expected = Settings(theme: "", fontSize: 100, tags: [])
        for number in ["1e2", "100", "100.0"] {
            #expect(try codec.decode(Self.text(#"{"theme":"","fontSize":\#(number),"tags":[]}"#), column: "body") == expected)
        }
        #expect(try codec.encode(expected) == Self.text(#"{"theme":"","fontSize":\#(Self.writesPlainNumbers ? "100" : "1e2"),"tags":[]}"#))
        // Out of range or fractional is refused, not rounded.
        for number in ["2.5", "9223372036854775808"] {
            #expect(Self.refusal(SQLiteCodec<[Int]>.json([Int].self), Self.text("[\(number)]"))?.code == .invalidStoredValue)
        }
        let limits = [Int64.min, 9_007_199_254_740_993, Int64.max]
        let ints = SQLiteCodec<[Int64]>.json([Int64].self)
        #expect(try ints.decode(ints.encode(limits), column: "body") == limits)
    }

    @Test("SQL compares both spellings alike up to 2^53; beyond, 1.x's exponent spelling is a REAL")
    func spellingsInSQL() async throws {
        let database = try await SQLiteDatabase.open(.inMemory(), migrations: [])
        let row = try await database.read { (tx) throws(SQLiteError) in
            try tx.queryOne("""
                SELECT '{"n":1e2}' ->> '$.n' = 100, '{"n":100}' ->> '$.n' = 100,
                       typeof('{"n":1e2}' ->> '$.n'), typeof('{"n":100}' ->> '$.n'),
                       '{"n":9007199254740993e1}' ->> '$.n' = 90071992547409930,
                       '{"n":90071992547409930}' ->> '$.n' = 90071992547409930
                """)
        }
        await database.close()
        #expect(row?.values == [.integer(1), .integer(1), .text("real"), .text("integer"), .integer(0), .integer(1)])
    }

    // MARK: JSON values

    /// Compact texts both majors must return byte for byte from `.jsonText`.
    static let exactTexts = [
        #"{"big":18446744073709551616,"n":9007199254740993,"neg":-9007199254740993}"#,
        #"{"price":0.10,"exp":1.5E3,"zero":-0,"long":0.1000000000000000055511151231257827}"#,
        "{\"caf\u{E9}\":1,\"cafe\u{301}\":2}",
        #"{"null":null,"empty":"","false":false,"object":{},"array":[]}"#,
        "null", "false", #""""#, "0", "1e400",
    ]

    @Test("Exact text: numbers, look-alike keys and empty values keep their bytes", arguments: exactTexts)
    func exactText(_ text: String) throws {
        let codec = SQLiteCodec<JSON>.jsonText
        #expect(try codec.encode(codec.decode(Self.text(text), column: "body")) == Self.text(text))
    }

    @Test("Exact text keeps the value, not the bytes: whitespace and escapes are normalized")
    func normalizedText() throws {
        let codec = SQLiteCodec<JSON>.jsonText
        let original = Self.text(#"{ "a" : "\u00e9\/", "b": 1.0 }"#)
        let rewritten = try codec.encode(codec.decode(original, column: "body"))
        #expect(rewritten == Self.text(#"{"a":"é/","b":1.0}"#))
        #expect(try codec.decode(rewritten, column: "body") == codec.decode(original, column: "body"))
    }

    @Test("Malformed text, duplicate names and exceeded limits are refused, naming the column")
    func refusedText() {
        let nested = String(repeating: "[", count: 129) + String(repeating: "]", count: 129)
        let refused: [SQLiteRawValue] =
            ["", "{", "[1,]", "{a:1}", "01", "NaN", #"{"a":1,"a":2}"#, #"{"\u0061":1,"a":2}"#, #""\ud800""#, "\u{FEFF}1", "1 2",
             "// c\n1", nested, String(repeating: "9", count: 4097), "\"" + String(repeating: "a", count: 8 << 20) + "a\""].map(Self.text)
            + [.text([0x22, 0xFF, 0x22]), .blob(Array("{}".utf8)), .null, .integer(1)]
        for stored in refused {
            let error = Self.refusal(.jsonText, stored)
            #expect(error?.code == .invalidStoredValue && error?.column == "body", "\(String(describing: stored).prefix(60))")
        }
    }

    @Test("Canonical JSON admits what binary64 spells exactly and refuses the rest")
    func canonicalContract() throws {
        let codec = SQLiteCodec<JSON>.canonicalJSON
        for (text, canonical) in [
            ("9007199254740992", "9007199254740992"), ("0.10", "0.1"), ("1E3", "1000"), ("1e22", "1e+22"), ("1.0", "1"),
            ("null", "null"), ("false", "false"), (#""""#, #""""#),
            // Names sort by UTF-16 code units and are never normalized.
            ("{\"\u{E9}\":1,\"e\u{301}\":2}", "{\"e\u{301}\":2,\"\u{E9}\":1}"),
        ] {
            let value = try JSON.parse(text)
            let stored = try codec.encode(value)
            #expect(stored == .blob(Array(canonical.utf8)), "\(text)")
            #expect(try codec.decode(stored, column: "body") == value, "\(text)")
        }
        for text in ["9007199254740993", "18446744073709551617", "0.1000000000000000055511151231257827", "1e400", "1e-400"] {
            let value = try JSON.parse(text)
            #expect(throws: SQLiteError.self, "\(text)") { _ = try codec.encode(value) }
        }
        for bytes in ["1.0", "1e3", " 1", #"{"b":1,"a":2}"#, #""\u00e9""#, #"{"a":1,"a":1}"#] {
            #expect(Self.refusal(codec, .blob(Array(bytes.utf8)))?.code == .invalidStoredValue, "\(bytes)")
        }
        #expect(Self.refusal(codec, Self.text("1"))?.code == .invalidStoredValue)
    }

    // MARK: On disk

    @Test("1.x rows, original bytes and empty values survive a rollback, close and reopen")
    func reopen() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("compatibility.sqlite")
        let migrations = [SQLiteMigration(version: 1, name: "documents", sql: """
            CREATE TABLE documents (id TEXT PRIMARY KEY, body TEXT, original BLOB) STRICT;
            """)]
        // Original bytes: whitespace, escapes, number spelling and a repeated name.
        let original = Array("{ \"a\" : 1.0,\r\n \"a\":\"\\u00e9 e\u{301}\" }\n".utf8)
        let order = Self.text(Self.storedBy1x)
        let rows: [(String, SQLiteRawValue)] = [
            ("order", order), ("sql-null", .null), ("json-null", Self.text("null")), ("empty", Self.text(#""""#)),
            ("false", Self.text("false")), ("absent", Self.text("{}")), ("member-null", Self.text(#"{"a":null}"#)),
        ]
        do {
            let database = try await SQLiteDatabase.open(.init(path: path), migrations: migrations)
            try await database.write { (tx) throws(SQLiteError) in
                for (id, body) in rows {
                    try tx.executeRaw("INSERT INTO documents VALUES (?, ?, ?)", [.text(Array(id.utf8)), body, .blob(original)])
                }
            }
            // The codec refuses the value after the update, so the update must not stay.
            let error = await caught {
                try await database.write { (tx) throws(SQLiteError) in
                    try tx.execute("UPDATE documents SET body = 'null', original = x''")
                    _ = try SQLiteCodec<JSON>.canonicalJSON.encode(.number(JSONNumber(integer: 9_007_199_254_740_993)))
                }
            }
            #expect(error?.code == .invalidArgument)
            await database.close()
        }
        let database = try await SQLiteDatabase.open(.init(path: path), migrations: migrations)
        let stored = try await database.read { (tx) throws(SQLiteError) in
            try tx.queryRaw("SELECT id, body, original FROM documents ORDER BY rowid", []).map(\.values)
        }
        await database.close()
        #expect(stored == rows.map { [.text(Array($0.0.utf8)), $0.1, .blob(original)] })
        let codec = SQLiteCodec<JSON?>.optional(.jsonText)
        let values = try stored.dropFirst().map { try codec.decode($0[1], column: "body") }
        #expect(values == [nil, .null, .string(""), .boolean(false), try JSON.parse("{}"), try JSON.parse(#"{"a":null}"#)])
        #expect(try SQLiteCodec<Order>.json(Order.self).decode(stored[0][1], column: "body").price == Self.order.price)
        // The original has a repeated name: only the BLOB can keep it.
        #expect(Self.refusal(.jsonText, .text(original))?.code == .invalidStoredValue)
    }
}
#endif
