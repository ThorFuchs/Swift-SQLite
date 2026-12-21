// SPDX-License-Identifier: Apache-2.0
import Foundation
import SQLiteSwift

/// The outcome of one scenario in the capability matrix.
enum Verdict: String, Codable {
    /// Ran and every check held.
    case pass
    /// Deliberately not run here: it waits for a decision or for work outside this consumer.
    case hold
    /// Ran and a check failed.
    case fail
}

struct ScenarioResult: Codable {
    var id: String
    var issue: String
    var verdict: Verdict
    var milliseconds: Double
    var checks: Int
    var detail: String
}

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Collects the checks of one scenario.
final class Checks: @unchecked Sendable {
    private(set) var count = 0
    private(set) var notes: [String] = []

    func expect(_ condition: Bool, _ what: @autoclosure () -> String) throws {
        count += 1
        guard condition else { throw CheckFailure(description: what()) }
    }

    func note(_ text: String) { notes.append(text) }
}

/// The SQLiteError an operation threw, or nil when it succeeded.
func sqliteError<T>(_ operation: () async throws -> T) async -> SQLiteError? {
    do {
        _ = try await operation()
        return nil
    } catch let error as SQLiteError {
        return error
    } catch {
        return nil
    }
}

/// A fresh directory for one scenario's files, removed by `cleanUp()`.
final class Scratch: @unchecked Sendable {
    let directory: URL
    init(_ name: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("integrated-consumer-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func path(_ file: String) -> String { directory.appendingPathComponent(file).path }
    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

/// A one-shot signal that a closure on a connection thread can wait for, with a bound.
final class Signal: @unchecked Sendable {
    private let condition = NSCondition()
    private var raised = false
    func raise() {
        condition.lock(); raised = true; condition.broadcast(); condition.unlock()
    }
    /// Whether the signal arrived within `seconds`.
    func wait(seconds: Double) -> Bool {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !raised { if !condition.wait(until: deadline) { return raised } }
        return true
    }
}

/// SplitMix64: a small deterministic generator, so every run sees the same data.
struct Generator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: Range<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0..<items.count)] }
    mutating func bytes(_ count: Int) -> [UInt8] {
        var out = [UInt8](); out.reserveCapacity(count + 8)
        while out.count < count { withUnsafeBytes(of: next().littleEndian) { out.append(contentsOf: $0) } }
        return Array(out.prefix(count))
    }
}

func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
    let d = ContinuousClock.now - start
    return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}
