// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift

/// Which stored row a snapshot came from, and which change of it.
///
/// - The **revision** starts at 1 and grows by one with every managed update.
/// - The **incarnation** is 16 random bytes set when the row is inserted and never
///   changed. A row deleted and inserted again under the same key gets a new
///   incarnation, so an old snapshot never matches it (no ABA).
public struct SQLiteRecordVersion: Sendable, Hashable, CustomStringConvertible {
    /// Counts writes to the row since it was inserted, starting at 1.
    public let revision: Int64
    /// Random bytes chosen when the row was inserted; a reinserted key gets new ones.
    public let incarnation: [UInt8]

    /// The number of bytes in an incarnation.
    public static let incarnationByteCount = 16

    /// A version from its parts. `revision` must be at least 1 and `incarnation`
    /// 16 bytes.
    public init(revision: Int64, incarnation: [UInt8]) throws(SQLiteError) {
        guard revision >= 1 else { throw .invalidArgument("a revision is at least 1, got \(revision)") }
        guard incarnation.count == Self.incarnationByteCount else {
            throw .invalidArgument("an incarnation has 16 bytes, got \(incarnation.count)")
        }
        self.revision = revision
        self.incarnation = incarnation
    }

    init(stored revision: SQLiteRawValue, incarnation: SQLiteRawValue,
         revisionColumn: String, incarnationColumn: String) throws(SQLiteError) {
        guard case .integer(let value) = revision, value >= 1 else {
            throw .invalidStoredValue(column: revisionColumn, reason: "expected an INTEGER of at least 1, found \(revision)")
        }
        guard case .blob(let bytes) = incarnation, bytes.count == Self.incarnationByteCount else {
            throw .invalidStoredValue(column: incarnationColumn, reason: "expected a 16-byte BLOB, found \(incarnation)")
        }
        self.revision = value
        self.incarnation = bytes
    }

    /// 16 fresh random bytes for a new row.
    package static func newIncarnation() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<incarnationByteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    public var description: String {
        let hex = incarnation.prefix(4).map { byte in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
        return "r\(revision)/\(hex)…"
    }
}

/// An immutable record value together with the version it was read at.
public struct SQLiteRecordSnapshot<Record: SQLiteRecord>: Sendable, Equatable {
    /// The record as it was read.
    public let value: Record
    /// The version the record was read at; pass it as the expectation of a write.
    public let version: SQLiteRecordVersion

    /// Creates a snapshot.
    ///
    /// - Parameters:
    ///   - value: The record.
    ///   - version: The version it was read at.
    public init(value: Record, version: SQLiteRecordVersion) {
        self.value = value
        self.version = version
    }
}

extension SQLiteRecordSnapshot: Hashable where Record: Hashable {}
