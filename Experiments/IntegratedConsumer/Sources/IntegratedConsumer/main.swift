// SPDX-License-Identifier: Apache-2.0
// I1 (#72): runs every scenario against one managed database per scenario and prints a
// capability matrix. `--report <file>` also writes it as JSON (no paths, no host names).
import Foundation
import SQLiteSwift
import SQLiteSwiftVector

struct Environment: Codable {
    /// The Swift-SQLite source and toolchain, as run.sh passes them.
    var swiftSQLite: String
    var toolchain: String
    var build: String
    var vectorTrait: Bool
    var platform: String
    var architecture: String
    var sqliteVersion: String
    var sqliteSourceID: String
    var vectorExtension: String?
}

struct Report: Codable {
    var schema = 1
    var environment: Environment
    var results: [ScenarioResult]
}

func environment() async throws -> Environment {
    let database = try await SQLiteDatabase.open(.inMemory(), migrations: [])
    let row = try await database.read { (tx) throws(SQLiteError) in
        try tx.queryOne("SELECT sqlite_version(), sqlite_source_id()")
    }
    await database.close()
    #if os(macOS)
    let platform = "macOS"
    #elseif os(iOS)
    let platform = "iOS"
    #elseif os(Linux)
    let platform = "Linux"
    #else
    let platform = "other"
    #endif
    #if arch(arm64)
    let architecture = "arm64"
    #elseif arch(x86_64)
    let architecture = "x86_64"
    #else
    let architecture = "other"
    #endif
    #if DEBUG
    let build = "debug"
    #else
    let build = "release"
    #endif
    #if Vector
    let vectorTrait = true
    #else
    let vectorTrait = false
    #endif
    let process = ProcessInfo.processInfo.environment
    return Environment(swiftSQLite: process["CONSUMER_SWIFT_SQLITE"] ?? "unknown",
                       toolchain: process["CONSUMER_TOOLCHAIN"] ?? "unknown", build: build, vectorTrait: vectorTrait, platform: platform, architecture: architecture,
                       sqliteVersion: try row?.text(0) ?? "?", sqliteSourceID: try row?.text(1) ?? "?",
                       vectorExtension: SQLiteVectorSearch.extensionVersion)
}

var results: [ScenarioResult] = []

@MainActor func run(_ id: String, issue: String, _ body: (Checks, Scratch) async throws -> Void) async {
    let checks = Checks()
    let start = ContinuousClock.now
    var verdict = Verdict.pass
    var detail = ""
    do {
        let scratch = try Scratch(id)
        defer { scratch.cleanUp() }
        try await body(checks, scratch)
    } catch {
        verdict = .fail
        detail = "\(error)"
    }
    let ms = elapsedMilliseconds(since: start)
    if verdict == .pass { detail = checks.notes.joined(separator: " ") }
    results.append(ScenarioResult(id: id, issue: issue, verdict: verdict, milliseconds: ms, checks: checks.count, detail: detail))
}

@MainActor func hold(_ id: String, issue: String, _ reason: String) {
    results.append(ScenarioResult(id: id, issue: issue, verdict: .hold, milliseconds: 0, checks: 0, detail: reason))
}

let env = try await environment()

await run("coherent-revision", issue: "#65 #69") { c, s in try await coherentRevision(c, path: s.path("store.sqlite")) }
hold("kvsqlite-consumer", issue: "#69",
     "Swift-KV's SQLite adapter isn't published yet; this consumer uses its own SQL-only key-value fixture.")
await run("read-queries", issue: "#67") { c, s in try await readQueries(c, path: s.path("store.sqlite")) }
await run("typed-projections", issue: "#67") { c, s in try await typedProjections(c, path: s.path("store.sqlite")) }
hold("swift-sql-adapter", issue: "#67",
     "Query construction with Swift-SQL runs only in its own consumer graph; its adapter isn't remotely consumable yet.")
await run("managed-invalidation", issue: "#68") { c, s in try await managedInvalidation(c, path: s.path("store.sqlite")) }
hold("observed-projections", issue: "#68",
     "SQLiteModelStore.projection(reading:) is proposed in an open pull request, not on the pinned revision.")
await run("lexical-search", issue: "#66") { c, s in try await lexicalSearch(c, path: s.path("store.sqlite")) }
if SQLiteVectorSearch.isAvailable {
    await run("vector-hybrid-search", issue: "#66") { c, s in try await vectorAndHybridSearch(c, path: s.path("store.sqlite")) }
} else {
    await run("vector-unavailable", issue: "#66") { c, s in try await optionalFeaturesUnavailable(c, path: s.path("store.sqlite")) }
}
await run("payload-ranges", issue: "#70") { c, s in try await payloadRanges(c, path: s.path("store.sqlite")) }
await run("reconstruction", issue: "#71") { c, s in
    try await reconstruction(c, path: s.path("store.sqlite"), backupPath: s.path("backup.sqlite"))
}
hold("logical-changesets", issue: "#71",
     "The session extension isn't in the shipping engine; enabling it changes compile options (owner decision).")
await run("read-only-sources", issue: "#72 / Content Collections #35") { c, s in try await readOnlySources(c, scratch: s) }

print("== Swift-SQLite integrated consumer: \(env.platform) \(env.architecture), \(env.build), vector trait \(env.vectorTrait ? "on" : "off")")
print("   SQLite \(env.sqliteVersion) (\(env.sqliteSourceID.prefix(30))…), SQLite-Vector \(env.vectorExtension ?? "not built")")
for r in results {
    let time = r.verdict == .hold ? "" : String(format: "%8.1f ms", r.milliseconds)
    print("\(r.verdict.rawValue.uppercased().padding(toLength: 5, withPad: " ", startingAt: 0)) \(r.id.padding(toLength: 22, withPad: " ", startingAt: 0)) \(r.issue.padding(toLength: 30, withPad: " ", startingAt: 0)) \(String(r.checks).padding(toLength: 3, withPad: " ", startingAt: 0)) checks \(time)")
    if !r.detail.isEmpty { print("      \(r.detail)") }
}

let arguments = CommandLine.arguments
if let i = arguments.firstIndex(of: "--report"), i + 1 < arguments.count {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(Report(environment: env, results: results)).write(to: URL(fileURLWithPath: arguments[i + 1]))
}
exit(results.contains { $0.verdict == .fail } ? 1 : 0)
