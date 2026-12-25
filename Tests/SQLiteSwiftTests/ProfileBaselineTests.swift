// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLiteSwift
import SQLiteSwiftTesting
import Testing

// P0 (#63): an executable capability baseline for the SQLite engine behind
// SQLiteSwift. Every probe runs real SQL through the package's own connections, so
// the result describes the engine in this process, never an installed sqlite3 CLI.
// Compile options are recorded, but only observed behavior counts as support.
//
// Run:    swift test --filter ProfileBaselineTests
// Report: SQLITE_PROFILE_REPORT=capability-report.json swift test --filter ProfileBaselineTests
//
// The report holds no file paths, host names or other machine details beyond
// platform, architecture, build configuration and the engine itself.

// MARK: - Model

/// What a probe established.
enum ProbeStatus: String, Sendable, Hashable, CaseIterable {
    /// Observed working through SQLiteSwift.
    case pass
    /// The engine lacks the feature (no such function, module or option behavior).
    case unsupported
    /// SQLiteSwift's authorizer refused it: not observable here, not proven missing.
    case denied
    /// The feature answered, but not as the profile requires.
    case fail
}

/// One probe's outcome and a short, path-free piece of evidence.
struct ProbeResult: Sendable, Hashable {
    var status: ProbeStatus
    var evidence: String

    static func pass(_ evidence: String) -> ProbeResult { ProbeResult(status: .pass, evidence: evidence) }
    static func fail(_ evidence: String) -> ProbeResult { ProbeResult(status: .fail, evidence: evidence) }
    static func unsupported(_ evidence: String) -> ProbeResult { ProbeResult(status: .unsupported, evidence: evidence) }
}

/// A named set of capabilities that must all pass.
struct CapabilityProfile: Sendable {
    var name: String
    var required: [String]

    /// The operational SQL profile this repository ships on Linux by default.
    static let operational = CapabilityProfile(name: "operational", required: [
        "strictTables", "foreignKeys", "dqsDisabled", "bindings", "stableOrder", "joinGroupBy",
        "recursiveCTE", "windowFunctions", "jsonText", "jsonb", "fts5", "resultLimits",
        "operationBudget", "extensionLoadingBlocked",
    ])

    /// Operational plus vector search, which no engine in this package provides yet
    /// (#66). Used as the explicit negative control.
    static let hybridSearch = CapabilityProfile(
        name: "hybridSearch", required: operational.required + ["sqliteVector"])

    func missing(in features: [String: ProbeResult]) -> [String] {
        required.filter { features[$0]?.status != .pass }
    }
}

/// Thrown when a requested profile cannot be satisfied: never a silent fallback.
struct ProfileUnsatisfied: Error, Equatable {
    var profile: String
    var missing: [String]
}

/// Everything one run observed.
struct CapabilityBaseline: Sendable {
    var settings: SQLiteEffectiveSettings
    var sqlVersion: String
    var sqlSourceID: String
    /// Readers run with `query_only`, so foreign keys only matter on the writer.
    var readerForeignKeys: Bool
    var readerQueryOnly: Bool
    var features: [String: ProbeResult]
    var expectedEngine: VendoredEngine?

    func require(_ profile: CapabilityProfile) throws(ProfileUnsatisfied) {
        let missing = profile.missing(in: features)
        guard missing.isEmpty else { throw ProfileUnsatisfied(profile: profile.name, missing: missing) }
    }
}

/// The vendored amalgamation as its checked-in files describe it. Read from the
/// checkout next to this file; absent where tests run without sources (devices).
struct VendoredEngine: Sendable, Hashable {
    var version: String
    var sourceID: String
    var sqlite3cSHA256: String?
    var sqlite3hSHA256: String?

    static func load(testFile: String = #filePath) -> VendoredEngine? {
        let root = URL(fileURLWithPath: testFile)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let base = root.appendingPathComponent("Sources/CSQLiteSwift")
        guard let header = try? String(contentsOf: base.appendingPathComponent("include/sqlite3.h"), encoding: .utf8),
              let version = macro("SQLITE_VERSION", in: header),
              let sourceID = macro("SQLITE_SOURCE_ID", in: header)
        else { return nil }
        let provenance = (try? String(contentsOf: base.appendingPathComponent("PROVENANCE.md"), encoding: .utf8)) ?? ""
        return VendoredEngine(
            version: version, sourceID: sourceID,
            sqlite3cSHA256: hash(after: "`sqlite3.c` SHA-256", in: provenance),
            sqlite3hSHA256: hash(after: "`include/sqlite3.h` SHA-256", in: provenance))
    }

    private static func macro(_ name: String, in header: String) -> String? {
        for line in header.split(separator: "\n") where line.hasPrefix("#define \(name) ") {
            let parts = line.split(separator: "\"")
            if parts.count >= 2 { return String(parts[1]) }
        }
        return nil
    }

    private static func hash(after label: String, in text: String) -> String? {
        guard let line = text.split(separator: "\n").first(where: { $0.contains(label) }) else { return nil }
        let parts = line.split(separator: "`")
        return parts.last { $0.count == 64 && $0.allSatisfy(\.isHexDigit) }.map(String.init)
    }
}

// MARK: - Probes

enum CapabilityProbe {
    /// Turns a thrown error into a status: refusals by the authorizer are `denied`,
    /// a missing function or module is `unsupported`, anything else is `fail`.
    static func classify(_ error: SQLiteError) -> ProbeResult {
        let text = error.description
        if error.code == .notAuthorized { return ProbeResult(status: .denied, evidence: text) }
        for marker in ["no such function", "no such module", "unknown tokenizer"] where text.contains(marker) {
            return .unsupported(text)
        }
        return .fail(text)
    }

    /// Runs `body` in a write transaction that is always rolled back, so probes stay
    /// independent and leave nothing behind.
    static func run(
        _ database: SQLiteDatabase,
        _ body: @escaping @Sendable (SQLiteTransaction) throws(SQLiteError) -> ProbeResult
    ) async -> ProbeResult {
        do {
            return try await database.writeOrRollback { (tx) throws(SQLiteError) in .rollback(try body(tx)) }
        } catch {
            return classify(error)
        }
    }

    /// The error `operation` threw, or `nil`.
    static func refusal(_ operation: () throws(SQLiteError) -> Void) -> SQLiteError? {
        do throws(SQLiteError) {
            try operation()
            return nil
        } catch {
            return error
        }
    }

    static func texts(_ rows: [SQLiteRow]) -> String {
        rows.map { $0.values.map(\.description).joined(separator: "|") }.joined(separator: ";")
    }

    static func strictTables(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        try tx.execute("CREATE TABLE p_strict (i INTEGER, t TEXT) STRICT")
        try tx.execute("INSERT INTO p_strict VALUES (?, ?)", [.text("12"), .integer(7)])
        let row = try tx.queryOne("SELECT typeof(i), i, typeof(t), t FROM p_strict")
        guard let row, row.values == [.text("integer"), .integer(12), .text("text"), .text("7")] else {
            return .fail("lossless coercion not observed: \(row.map { texts([$0]) } ?? "no row")")
        }
        let refused = refusal { () throws(SQLiteError) in
            try tx.execute("INSERT INTO p_strict VALUES (?, NULL)", [.text("abc")])
        }
        guard let refused, refused.code == .constraint else {
            return .fail("non-integer text accepted into INTEGER column of a STRICT table")
        }
        return .pass("'12'->12 coerced, 'abc' refused (\(refused.code))")
    }

    static func foreignKeys(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        try tx.execute("CREATE TABLE p_parent (id INTEGER PRIMARY KEY)")
        try tx.execute("CREATE TABLE p_child (parent INTEGER NOT NULL REFERENCES p_parent(id))")
        try tx.execute("INSERT INTO p_parent VALUES (1)")
        try tx.execute("INSERT INTO p_child VALUES (1)")
        let orphan = refusal { () throws(SQLiteError) in try tx.execute("INSERT INTO p_child VALUES (?)", [.integer(99)]) }
        let parentDelete = refusal { () throws(SQLiteError) in try tx.execute("DELETE FROM p_parent WHERE id = 1") }
        guard orphan?.code == .constraint, parentDelete?.code == .constraint else {
            return .fail("orphan insert or referenced delete was accepted on the writer")
        }
        return .pass("writer refuses orphan insert and referenced delete")
    }

    static func dqsDisabled(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let dml = refusal { () throws(SQLiteError) in _ = try tx.query(#"SELECT "p_no_such_identifier""#) }
        let ddl = refusal { () throws(SQLiteError) in
            try tx.execute(#"CREATE TABLE p_dqs (a TEXT CHECK (a <> "p_literal"))"#)
        }
        switch (dml, ddl) {
        case (let dml?, let ddl?) where dml.description.contains("no such column") && ddl.description.contains("no such column"):
            return .pass("double-quoted identifiers never become string literals (DML and DDL)")
        default:
            return .unsupported("double-quoted string literal accepted: DML \(dml == nil ? "accepted" : "refused"), DDL \(ddl == nil ? "accepted" : "refused")")
        }
    }

    static func bindings(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        try tx.execute("CREATE TABLE p_bind (t TEXT, b BLOB, i INTEGER, r REAL, n ANY)")
        let values: [SQLiteRawValue] = [.text([0x61, 0x00, 0x62, 0xC3, 0xA9]), .blob([0x00, 0xFF, 0x00]),
                                        .integer(.max), .real(-0.5), .null]
        try tx.executeRaw("INSERT INTO p_bind VALUES (?, ?, ?, ?, ?)", values)
        let rows = try tx.queryRaw("SELECT t, b, i, r, n FROM p_bind")
        guard rows.count == 1, rows[0].values == values else {
            return .fail("bound values did not round-trip byte for byte")
        }
        let injected = try tx.query("SELECT count(*) FROM p_bind WHERE t = ?", [.text("' OR 1=1 --")])
        guard injected.first?.values == [.integer(0)] else { return .fail("bound text was interpreted as SQL") }
        let mismatch = refusal { () throws(SQLiteError) in _ = try tx.query("SELECT ?, ?", [.integer(1)]) }
        guard mismatch != nil else { return .fail("a missing binding was accepted") }
        return .pass("TEXT with NUL, BLOB, Int64.max, REAL, NULL round-trip; binding count checked")
    }

    static func stableOrder(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        try tx.execute("CREATE TABLE p_order (k INTEGER NOT NULL, v TEXT NOT NULL)")
        for (k, v) in [(2, "b"), (1, "c"), (2, "a"), (1, "a")] {
            try tx.execute("INSERT INTO p_order VALUES (?, ?)", [.integer(Int64(k)), .text(v)])
        }
        let got = texts(try tx.query("SELECT k, v FROM p_order ORDER BY k, v COLLATE BINARY"))
        let expected = "1|'a';1|'c';2|'a';2|'b'"
        return got == expected ? .pass("total order with tie-breaker: \(got)") : .fail("got \(got)")
    }

    static func joinGroupBy(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        try tx.executeScript("""
            CREATE TABLE p_authors (id INTEGER PRIMARY KEY, name TEXT NOT NULL) STRICT;
            CREATE TABLE p_posts (id INTEGER PRIMARY KEY, author INTEGER NOT NULL REFERENCES p_authors(id), words INTEGER NOT NULL) STRICT;
            INSERT INTO p_authors VALUES (1, 'ada'), (2, 'bob'), (3, 'cy');
            INSERT INTO p_posts VALUES (10, 1, 100), (11, 1, 50), (12, 2, 7);
            """)
        let got = texts(try tx.query("""
            SELECT a.name, count(p.id), coalesce(sum(p.words), 0)
            FROM p_authors a LEFT JOIN p_posts p ON p.author = a.id
            GROUP BY a.id HAVING count(p.id) >= ? ORDER BY a.name
            """, [.integer(0)]))
        let expected = "'ada'|2|150;'bob'|1|7;'cy'|0|0"
        return got == expected ? .pass("LEFT JOIN + GROUP BY + HAVING: \(got)") : .fail("got \(got)")
    }

    static func recursiveCTE(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let row = try tx.queryOne("""
            WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < ?)
            SELECT sum(x), count(*) FROM n
            """, [.integer(10)])
        return row?.values == [.integer(55), .integer(10)] ? .pass("sum 1...10 = 55") : .fail("got \(row.map { texts([$0]) } ?? "-")")
    }

    static func windowFunctions(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let got = texts(try tx.query("""
            WITH t(g, v) AS (VALUES ('a', 3), ('a', 1), ('b', 2))
            SELECT g, v, row_number() OVER (PARTITION BY g ORDER BY v),
                   sum(v) OVER (PARTITION BY g ORDER BY v ROWS UNBOUNDED PRECEDING)
            FROM t ORDER BY g, v
            """))
        let expected = "'a'|1|1|1;'a'|3|2|4;'b'|2|1|2"
        return got == expected ? .pass("row_number and running sum: \(got)") : .fail("got \(got)")
    }

    static func jsonText(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let doc = #"{"a":{"b":"x"},"n":9007199254740993,"tags":["s","q"]}"#
        let row = try tx.queryOne("""
            SELECT json_extract(?1, '$.a.b'), ?1 ->> '$.n', json_valid(?1), json_valid(?2),
                   json_array_length(?1, '$.tags'), json_type(?1, '$.missing') IS NULL
            """, [.text(doc), .text("{")])
        let expected: [SQLiteValue] = [.text("x"), .integer(9_007_199_254_740_993), .integer(1), .integer(0), .integer(2), .integer(1)]
        return row?.values == expected
            ? .pass("paths, exact int64 above 2^53, validity, arrays, missing member")
            : .fail("got \(row.map { texts([$0]) } ?? "-")")
    }

    static func jsonb(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let doc = #"{"b":[1,2],"a":null}"#
        let row = try tx.queryOne(
            "SELECT typeof(jsonb(?1)), json(jsonb(?1)), json_valid(jsonb(?1), 8), jsonb(?1) ->> '$.b[1]'",
            [.text(doc)])
        let expected: [SQLiteValue] = [.text("blob"), .text(doc), .integer(1), .integer(2)]
        return row?.values == expected
            ? .pass("jsonb() is a BLOB, json(jsonb(x)) == x, json_valid(...,8), path on JSONB")
            : .fail("got \(row.map { texts([$0]) } ?? "-")")
    }

    static func fts5(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        try tx.execute("CREATE VIRTUAL TABLE p_fts USING fts5(title, body)")
        for (id, title, body) in [(1, "SQLite JSON", "documents in rows"), (2, "SQLite search", "sqlite full text"),
                                  (3, "Swift", "concurrency")] {
            try tx.execute("INSERT INTO p_fts (rowid, title, body) VALUES (?, ?, ?)",
                           [.integer(Int64(id)), .text(title), .text(body)])
        }
        let rows = try tx.query("SELECT rowid FROM p_fts WHERE p_fts MATCH ? ORDER BY bm25(p_fts), rowid", [.text("sqlite")])
        let ids = rows.map { $0.values.first ?? .null }
        guard Set(ids) == [.integer(1), .integer(2)] else { return .fail("MATCH returned \(texts(rows))") }
        return .pass("MATCH + bm25 ranking, order \(texts(rows))")
    }

    static func rtree(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        try tx.execute("CREATE VIRTUAL TABLE p_rtree USING rtree(id, x0, x1, y0, y1)")
        for (id, x0, x1) in [(1, 0.0, 2.0), (2, 5.0, 7.0), (3, 1.5, 6.0)] {
            try tx.execute("INSERT INTO p_rtree VALUES (?, ?, ?, 0, 1)", [.integer(Int64(id)), .real(x0), .real(x1)])
        }
        let rows = try tx.query("SELECT id FROM p_rtree WHERE x1 >= ? AND x0 <= ? ORDER BY id", [.real(1.0), .real(1.8)])
        guard rows.map({ $0.values.first ?? .null }) == [.integer(1), .integer(3)] else {
            return .fail("range query returned \(texts(rows))")
        }
        return .pass("rtree range query, ids \(texts(rows))")
    }

    static func mathFunctions(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let row = try tx.queryOne("SELECT sqrt(16.0), pow(2, 10), floor(-1.5), round(pi(), 5)")
        guard let row, row.values == [.real(4), .real(1024), .real(-2), .real(3.14159)] else {
            return .fail("got \(row.map { texts([$0]) } ?? "-")")
        }
        return .pass("sqrt, pow, floor, pi")
    }

    static func percentile(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let row = try tx.queryOne("""
            WITH t(v) AS (VALUES (1.0), (2.0), (3.0), (4.0))
            SELECT median(v), percentile(v, 25), percentile_cont(v, 0.25), percentile_disc(v, 0.5) FROM t
            """)
        guard let row, row.values == [.real(2.5), .real(1.75), .real(1.75), .real(2)] else {
            return .fail("got \(row.map { texts([$0]) } ?? "-")")
        }
        return .pass("median, percentile, percentile_cont, percentile_disc")
    }

    static func extensionLoadingBlocked(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let refused = refusal { () throws(SQLiteError) in _ = try tx.query("SELECT load_extension(?)", [.text("p_none")]) }
        guard let refused else { return .fail("load_extension() ran") }
        return .pass("load_extension() refused: \(refused.description)")
    }

    static func sqliteVector(_ tx: SQLiteTransaction) throws(SQLiteError) -> ProbeResult {
        let row = try tx.queryOne("SELECT vector_version()")
        return .pass("vector_version() = \(row.map { texts([$0]) } ?? "-")")
    }

    /// Runs every probe against a fresh file database with the default
    /// configuration (WAL, four readers, foreign keys on).
    static func baseline() async throws -> CapabilityBaseline {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("profile.sqlite")
        let database = try await SQLiteDatabase.open(SQLiteConfiguration(path: path), migrations: [])
        do {
            let settings = try await database.effectiveSettings()
            let (version, sourceID) = try await database.write { (tx) throws(SQLiteError) -> (String, String) in
                guard let row = try tx.queryOne("SELECT sqlite_version(), sqlite_source_id()") else { return ("", "") }
                return (try row.text(0), try row.text(1))
            }
            let (readerForeignKeys, readerQueryOnly) = try await database.read { (tx) throws(SQLiteError) in
                (try tx.scalar("PRAGMA foreign_keys") == .integer(1), try tx.scalar("PRAGMA query_only") == .integer(1))
            }
            var features: [String: ProbeResult] = [:]
            let probes: [(String, @Sendable (SQLiteTransaction) throws(SQLiteError) -> ProbeResult)] = [
                ("strictTables", strictTables), ("foreignKeys", foreignKeys), ("dqsDisabled", dqsDisabled),
                ("bindings", bindings), ("stableOrder", stableOrder), ("joinGroupBy", joinGroupBy),
                ("recursiveCTE", recursiveCTE), ("windowFunctions", windowFunctions), ("jsonText", jsonText),
                ("jsonb", jsonb), ("fts5", fts5), ("rtree", rtree), ("mathFunctions", mathFunctions),
                ("percentile", percentile),
                ("extensionLoadingBlocked", extensionLoadingBlocked), ("sqliteVector", sqliteVector),
            ]
            for (name, body) in probes { features[name] = await run(database, body) }
            features["resultLimits"] = await resultLimits(database)
            features["operationBudget"] = await operationBudget(database)
            features["confinedDiagnostics"] = try await confinedDiagnostics(path: path, database: database)
            // Foreign keys guard writes. Readers must not be able to write at all;
            // whether they also enforce foreign keys is then irrelevant.
            if case .pass = features["foreignKeys"]?.status {
                let readerWrite = await caughtRead(database) { (tx) throws(SQLiteError) in
                    try tx.execute("INSERT INTO p_source DEFAULT VALUES")
                }
                if readerQueryOnly, readerWrite != nil {
                    features["foreignKeys"]?.evidence += "; readers are query_only (write refused), foreign_keys=\(readerForeignKeys ? 1 : 0)"
                } else {
                    features["foreignKeys"] = .fail("a reader connection accepted a write without foreign-key enforcement")
                }
            }
            await database.close()
            return CapabilityBaseline(
                settings: settings, sqlVersion: version, sqlSourceID: sourceID,
                readerForeignKeys: readerForeignKeys, readerQueryOnly: readerQueryOnly, features: features, expectedEngine: VendoredEngine.load())
        } catch {
            await database.close()
            throw error
        }
    }

    /// The error a read threw, or `nil`.
    static func caughtRead(
        _ database: SQLiteDatabase, _ body: @escaping @Sendable (SQLiteTransaction) throws(SQLiteError) -> Void
    ) async -> SQLiteError? {
        do {
            try await database.read(body)
            return nil
        } catch {
            return error
        }
    }

    static func resultLimits(_ database: SQLiteDatabase) async -> ProbeResult {
        do {
            let (rows, bytes) = try await database.read { (tx) throws(SQLiteError) in
                (refusal { () throws(SQLiteError) in
                    _ = try tx.query("SELECT column1 FROM (VALUES (1), (2), (3))", limits: SQLiteQueryLimits(maxRows: 2))
                 },
                 refusal { () throws(SQLiteError) in
                    _ = try tx.query("SELECT zeroblob(100)", limits: SQLiteQueryLimits(maxBytes: 10))
                 })
            }
            guard rows?.code == .rowLimitExceeded, bytes?.code == .resultTooLarge else {
                return .fail("row or byte limit not enforced: \(String(describing: rows)) / \(String(describing: bytes))")
            }
            return .pass("3 rows over maxRows 2 -> rowLimitExceeded; 100 bytes over maxBytes 10 -> resultTooLarge")
        } catch {
            return classify(error)
        }
    }

    static func operationBudget(_ database: SQLiteDatabase) async -> ProbeResult {
        let endless = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c"
        var codes: [SQLiteError.Code] = []
        for limits in [SQLiteOperationLimits(maxInstructions: 200_000), SQLiteOperationLimits(timeout: .milliseconds(50))] {
            do {
                _ = try await database.read(limits: limits) { (tx) throws(SQLiteError) in try tx.scalar(endless) }
                return .fail("an endless query finished under \(limits)")
            } catch {
                codes.append(error.code)
            }
        }
        guard codes == [.instructionLimitExceeded, .deadlineExceeded] else { return .fail("stopped with \(codes)") }
        return .pass("endless CTE stopped: instructionLimitExceeded, deadlineExceeded")
    }

    /// A confined read-only source refuses diagnostic SQL; SQLiteSwift's own
    /// readback still works. The refusal is reported as `denied`, not `unsupported`.
    static func confinedDiagnostics(path: String, database: SQLiteDatabase) async throws -> ProbeResult {
        try await database.write { (tx) throws(SQLiteError) in
            try tx.execute("CREATE TABLE IF NOT EXISTS p_source (id INTEGER PRIMARY KEY)")
        }
        let source = try await SQLiteSource.open(SQLiteSourceConfiguration(path: path, mode: .live))
        var result: ProbeResult
        do {
            let readback = try await source.effectiveSettings()
            do {
                _ = try await source.read { (tx) throws(SQLiteError) in try tx.queryRaw("PRAGMA compile_options", []) }
                result = .fail("a confined source ran PRAGMA compile_options")
            } catch {
                result = classify(error)
                result.evidence += "; effectiveSettings() readback still available (\(readback.compileOptions.count) options)"
            }
        } catch {
            result = classify(error)
        }
        await source.close()
        return result
    }
}

// MARK: - Report

enum CapabilityReport {
    static let schema = "swift-sqlite.capability-report"
    static let schemaVersion = 1

    /// Capabilities this harness does not probe; listed so absence is never read
    /// as support.
    static let unmeasured = ["sessionExtension", "incrementalBlobIO", "isolatedEngine", "vectorQuantization"]

    /// Existing suites that already cover behavior the profile depends on.
    static let coveredElsewhere = [
        "CommitOutcomeTests", "RollbackStoreTests", "MigrationChecksumTests", "ImageSourceTests",
        "ConfinementTests", "OperationLimitsTests", "LimitsTests", "ConcurrencyTests", "JSONTests",
    ]

    static var platform: String {
        #if os(Linux)
        "linux"
        #elseif os(macOS)
        "macos"
        #elseif os(iOS)
        "ios"
        #else
        "other"
        #endif
    }

    static var architecture: String {
        #if arch(x86_64)
        "x86_64"
        #elseif arch(arm64)
        "arm64"
        #else
        "other"
        #endif
    }

    static var environment: String {
        #if targetEnvironment(simulator)
        "simulator"
        #else
        "native"
        #endif
    }

    /// The compiler, to the minor version the language can see at compile time.
    static var compiler: String {
        #if compiler(>=6.5)
        ">=6.5"
        #elseif compiler(>=6.4)
        "6.4"
        #elseif compiler(>=6.3)
        "6.3"
        #else
        "6.2"
        #endif
    }

    static var configuration: String {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }

    static var linkage: String {
        #if os(Linux) || IsolatedEngine
        "vendored-amalgamation"
        #else
        "system"
        #endif
    }

    /// The defines Package.swift passes to the amalgamation (Linux, or any platform with IsolatedEngine).
    static let manifestDefines = [
        "THREADSAFE=1", "DQS=0", "DEFAULT_MEMSTATUS=0", "OMIT_LOAD_EXTENSION", "OMIT_DEPRECATED",
        "ENABLE_API_ARMOR", "MAX_EXPR_DEPTH=1000", "ENABLE_FTS5",
        "ENABLE_MATH_FUNCTIONS", "ENABLE_PERCENTILE", "ENABLE_RTREE",
    ]

    static func json(_ baseline: CapabilityBaseline) -> [String: Any] {
        let s = baseline.settings
        var engine: [String: Any] = [
            "linkage": linkage,
            "version": s.sqliteVersion,
            "sourceID": s.sqliteSourceID,
            "sqlFunctionsAgree": baseline.sqlVersion == s.sqliteVersion && baseline.sqlSourceID == s.sqliteSourceID,
            "compileOptions": s.compileOptions.sorted(),
        ]
        var asserted: [String] = []
        if linkage == "vendored-amalgamation" {
            engine["manifestDefines"] = manifestDefines
            asserted.append(contentsOf: manifestDefines.map { "define:\($0)" })
            if let vendored = baseline.expectedEngine {
                var expected: [String: Any] = ["version": vendored.version, "sourceID": vendored.sourceID,
                                               "hashesCheckedBy": "Scripts/verify-amalgamation.sh"]
                expected["sqlite3.c.sha256"] = vendored.sqlite3cSHA256
                expected["sqlite3.h.sha256"] = vendored.sqlite3hSHA256
                engine["expected"] = expected
                engine["matchesVendored"] = vendored.sourceID == s.sqliteSourceID && vendored.version == s.sqliteVersion
                asserted.append("vendored:\(vendored.version)")
            }
        }
        let features = baseline.features.mapValues { ["status": $0.status.rawValue, "evidence": $0.evidence] }
        func names(_ status: ProbeStatus) -> [String] {
            baseline.features.filter { $0.value.status == status }.map(\.key).sorted()
        }
        let profiles = [CapabilityProfile.operational, .hybridSearch].reduce(into: [String: Any]()) {
            let missing = $1.missing(in: baseline.features)
            $0[$1.name] = ["satisfied": missing.isEmpty, "required": $1.required, "missing": missing]
        }
        return [
            "schema": schema,
            "schemaVersion": schemaVersion,
            "build": ["platform": platform, "architecture": architecture, "environment": environment,
                      "compiler": compiler, "configuration": configuration],
            "engine": engine,
            "settings": [
                "journalMode": s.journalMode, "synchronous": s.synchronous, "foreignKeys": s.foreignKeys,
                "readerForeignKeys": baseline.readerForeignKeys, "readerQueryOnly": baseline.readerQueryOnly,
                "trustedSchema": s.trustedSchema,
                "pageSize": s.pageSize, "mmapSize": s.mmapSize, "maxLength": s.maxLength,
                "autoVacuum": "\(s.autoVacuum)", "busyTimeoutMilliseconds": Int(s.busyTimeout.components.seconds * 1000),
            ] as [String: Any],
            "features": features,
            "summary": ["asserted": asserted, "observed": names(.pass), "denied": names(.denied),
                        "missing": names(.unsupported), "failed": names(.fail), "unmeasured": unmeasured],
            "profiles": profiles,
            "coveredElsewhere": coveredElsewhere,
        ]
    }

    static func encode(_ object: [String: Any], pretty: Bool) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys])
    }
}

// MARK: - Tests

@Suite("P0 capability baseline", .timeLimit(.minutes(2)))
struct ProfileBaselineTests {
    @Test("The probe reads the engine linked into SQLiteSwift, not another sqlite3")
    func engineIdentity() async throws {
        let baseline = try await CapabilityProbe.baseline()
        let s = baseline.settings
        #expect(baseline.sqlVersion == s.sqliteVersion)
        #expect(baseline.sqlSourceID == s.sqliteSourceID)
        #expect(!s.compileOptions.isEmpty)
        #if os(Linux) || IsolatedEngine
        let vendored = try #require(baseline.expectedEngine)
        #expect(s.sqliteVersion == vendored.version)
        #expect(s.sqliteSourceID == vendored.sourceID)
        for option in CapabilityReport.manifestDefines {
            #expect(s.compileOptions.contains(option), "compile option \(option) missing")
        }
        #endif
    }

    @Test("Default settings: WAL, foreign keys on the writer, query-only readers, untrusted schema")
    func effectiveSettings() async throws {
        let baseline = try await CapabilityProbe.baseline()
        #expect(baseline.settings.journalMode == "wal")
        #expect(baseline.settings.foreignKeys)
        #expect(baseline.readerQueryOnly)
        #expect(!baseline.settings.trustedSchema)
        #expect(baseline.settings.maxLength == SQLiteLimits().hardMaxResultBytes)
    }

    @Test("The operational profile is satisfied by observed behavior")
    func operationalProfile() async throws {
        let baseline = try await CapabilityProbe.baseline()
        for (name, result) in baseline.features where result.status == .fail {
            Issue.record("\(name) failed: \(result.evidence)")
        }
        #if os(Linux) || IsolatedEngine
        #expect(throws: Never.self) { try baseline.require(.operational) }
        #else
        // Without the trait Apple platforms link the system SQLite; record, don't assume.
        print("operational missing on \(CapabilityReport.platform): \(CapabilityProfile.operational.missing(in: baseline.features))")
        #endif
    }

    @Test("A profile that needs a missing capability fails explicitly")
    func missingCapability() async throws {
        let baseline = try await CapabilityProbe.baseline()
        #expect(baseline.features["sqliteVector"]?.status == .unsupported)
        let error = #expect(throws: ProfileUnsatisfied.self) { try baseline.require(.hybridSearch) }
        #expect(error?.missing.contains("sqliteVector") == true)
        #if os(Linux) || IsolatedEngine
        #expect(error == ProfileUnsatisfied(profile: "hybridSearch", missing: ["sqliteVector"]))
        #endif
    }

    @Test("Diagnostics refused by a confined source are denied, not missing")
    func deniedDiagnostics() async throws {
        let baseline = try await CapabilityProbe.baseline()
        #expect(baseline.features["confinedDiagnostics"]?.status == .denied)
    }

    @Test("The report is versioned, machine-readable and free of paths")
    func report() async throws {
        let baseline = try await CapabilityProbe.baseline()
        let object = CapabilityReport.json(baseline)
        let pretty = try CapabilityReport.encode(object, pretty: true)
        let decoded = try #require(try JSONSerialization.jsonObject(with: pretty) as? [String: Any])
        #expect(decoded["schemaVersion"] as? Int == CapabilityReport.schemaVersion)
        let text = String(decoding: pretty, as: UTF8.self)
        #expect(!text.contains(NSTemporaryDirectory()))
        let current = FileManager.default.currentDirectoryPath
        if current != "/" { #expect(!text.contains(current)) }  // "/" in the iOS simulator
        #expect(!text.contains("profile.sqlite"))
        print("capability-report: " + String(decoding: try CapabilityReport.encode(object, pretty: false), as: UTF8.self))
        if let name = ProcessInfo.processInfo.environment["SQLITE_PROFILE_REPORT"], !name.isEmpty {
            try pretty.write(to: URL(fileURLWithPath: name))
        }
    }
}
