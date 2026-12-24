// SPDX-License-Identifier: Apache-2.0
import JSON
import JSONPatch
import JSONPath
import SQLiteSwift
import SQLiteSwiftJSON
import SQLiteSwiftModels
import SQLiteSwiftTesting
import Testing

/// JSON Pointer (RFC 6901), JSONPath (RFC 9535), SQLite paths, JSON Patch (RFC 6902) and
/// merge patch (RFC 7396) side by side on the same text. None is translated to another.
@Suite struct PathAndPatchTests {
    private static let text = #"{"a/b":1,"m~n":2,"a.b":3,"0":"key","items":["x","y","z"],"none":null}"#

    private func sql(_ expression: String, _ bindings: SQLiteValue...) async throws -> SQLiteValue? {
        let directory = try SQLiteTemporaryDirectory()
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: directory.file("scratch.sqlite")), migrations: [])
        do {
            let value = try await database.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT " + expression, bindings) }
            await database.close()
            return value
        } catch {
            await database.close()
            throw error
        }
    }
    private func extract(_ path: String) async throws -> SQLiteValue? { try await sql("?1 -> ?2", .text(Self.text), .text(path)) }
    private func pointer(_ pointer: String) throws -> JSON { try JSONPointer(parsing: pointer).resolve(in: JSON.parse(Self.text)) }
    private func query(_ path: String) throws -> [JSON] { try JSONPathCompiler().compile(path).evaluate(JSON.parse(Self.text)).map(\.value) }
    private func written(_ value: JSON) throws -> SQLiteValue {
        guard case .text(let bytes) = try SQLiteCodec<JSON>.jsonText.encode(value) else { return .null }
        return .text(String(decoding: bytes, as: UTF8.self))
    }

    @Test(arguments: [
        ("/a~1b", "$['a/b']", #"$."a/b""#), ("/m~0n", "$['m~n']", #"$."m~n""#), ("/a.b", "$['a.b']", #"$."a.b""#),
        ("/0", "$['0']", #"$."0""#), ("/items/0", "$.items[0]", "$.items[0]"), ("/items/2", "$.items[-1]", "$.items[#-1]"),
        ("/none", "$.none", "$.none"),
    ])
    func `Each syntax has its own spelling of the same place`(_ pointerText: String, _ jsonPath: String, _ sqlitePath: String) async throws {
        let value = try pointer(pointerText)
        #expect(try query(jsonPath) == [value])
        #expect(try await extract(sqlitePath) == written(value))
    }

    @Test func `A pointer token fits a key or an index; the two path languages say which`() async throws {
        let array = try JSON.parse(#"["first"]"#), object = try JSON.parse(#"{"0":"first"}"#)
        let token = try JSONPointer(parsing: "/0")
        #expect(try token.resolve(in: array) == token.resolve(in: object))
        #expect(try JSONPathCompiler().compile("$[0]").evaluate(object).isEmpty)
        #expect(try await sql("? -> '$[0]'", #"{"0":"first"}"#) == .null)
    }

    @Test func `A query selects many nodes; a SQLite path selects at most one`() async throws {
        #expect(try query("$.items[*]") == ["x", "y", "z"])
        for path in ["$.items[*]", "$..items", "$.items[-1]"] {
            _ = try JSONPathCompiler().compile(path)
            await #expect(throws: SQLiteError.self, "\(path)") { try await extract(path) }
        }
        #expect(throws: JSONPathCompilationFailure.self) { try query("$.items[#-1]") }
    }

    @Test func `A pointer or a bracketed name handed to SQLite finds nothing, without an error`() async throws {
        #expect(try pointer("/items/0") == "x")
        #expect(try await extract("/items/0") == .null)   // read as a member called "/items/0"
        #expect(try query("$['a.b']") == [3])
        #expect(try await extract("$['a.b']") == .null)   // brackets hold array indexes only
    }

    @Test func `An absent place: a pointer fails, a query is empty, SQLite gives NULL`() async throws {
        #expect(throws: (any Error).self) { try pointer("/missing") }
        #expect(try query("$.missing").isEmpty)
        #expect(try await extract("$.missing") == .null)
        #expect(try await extract("$.none") == .text("null"))
    }

    private func patched(_ patch: String, _ target: String) throws -> SQLiteValue {
        guard case .document(let value) = try JSONPatch(json: JSON.parse(patch)).applying(to: JSON.parse(target)) else { return .null }
        return try written(value)
    }

    @Test func `JSON Patch inserts into an array; json_insert doesn't and json_set overwrites`() async throws {
        let target = #"{"t":[1,2]}"#
        #expect(try patched(#"[{"op":"add","path":"/t/0","value":9}]"#, target) == .text(#"{"t":[9,1,2]}"#))
        #expect(try await sql("json_insert(?, '$.t[0]', 9)", .text(target)) == .text(target))
        #expect(try await sql("json_set(?, '$.t[0]', 9)", .text(target)) == .text(#"{"t":[9,2]}"#))
        // The vendored SQLite 3.54.1 has a function that shifts the elements like `add`.
        // Apple's older system SQLite may not, so ask the engine.
        if try await sql("count(*) FROM pragma_function_list WHERE name = 'json_array_insert'") != .integer(0) {
            #expect(try await sql("json_array_insert(?, '$.t[0]', 9)", .text(target)) == .text(#"{"t":[9,1,2]}"#))
        }
        // Appending is the case both have.
        #expect(try patched(#"[{"op":"add","path":"/t/-","value":9}]"#, target) == .text(#"{"t":[1,2,9]}"#))
        #expect(try await sql("json_insert(?, '$.t[#]', 9)", .text(target)) == .text(#"{"t":[1,2,9]}"#))
    }

    @Test func `A missing target fails a JSON Patch; SQLite's functions return the input or create parents`() async throws {
        let target = #"{"t":1}"#
        for operation in [#"[{"op":"replace","path":"/x","value":9}]"#, #"[{"op":"remove","path":"/x"}]"#, #"[{"op":"add","path":"/x/y","value":9}]"#] {
            #expect(throws: (any Error).self, "\(operation)") { try patched(operation, target) }
        }
        #expect(try await sql("json_replace(?, '$.x', 9)", .text(target)) == .text(target))
        #expect(try await sql("json_remove(?, '$.x')", .text(target)) == .text(target))
        #expect(try await sql("json_set(?, '$.x.y', 9)", .text(target)) == .text(#"{"t":1,"x":{"y":9}}"#))
        #expect(try await sql("json_set(?, '$.t.y', 9)", .text(target)) == .text(target))
    }

    @Test(arguments: [
        (#"{"p":0.10,"n":{"a":1,"b":2},"t":[1,2]}"#, #"{"n":{"a":null},"t":[3],"z":{"k":null}}"#),
        (#"{"a":1}"#, "null"), (#"{"a":1}"#, "[1]"), (#"{"a":[1]}"#, #"{"a":{"b":1,"c":null}}"#), ("[1,2]", #"{"a":"b"}"#),
        ("{\"\u{E9}\":1,\"e\u{301}\":2}", #"{"\u00e9":null}"#),
    ])
    func `json_patch is a merge patch and agrees with RFC 7396, number text included`(_ target: String, _ patch: String) async throws {
        let expected = try written(JSONMergePatch(JSON.parse(patch)).applying(to: JSON.parse(target)))
        #expect(try await sql("json_patch(?, ?)", .text(target), .text(patch)) == expected)
    }

    @Test func `Only JSON Patch can store null in a member; a merge patch removes it`() async throws {
        #expect(try patched(#"[{"op":"add","path":"/r","value":null}]"#, #"{"r":1}"#) == .text(#"{"r":null}"#))
        #expect(try await sql("json_patch(?, ?)", #"{"r":1}"#, #"{"r":null}"#) == .text("{}"))
    }

    @Test func `With repeated names SQLite patches one occurrence; Swift-JSON refuses the text`() async throws {
        let text = #"{"a":1,"a":2}"#
        #expect(try await sql("json_patch(?, ?)", .text(text), #"{"a":3}"#) == .text(#"{"a":3,"a":2}"#))
        #expect(throws: (any Error).self) { try JSON.parse(text) }
    }
}
