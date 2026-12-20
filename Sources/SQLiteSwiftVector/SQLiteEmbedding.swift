// SPDX-License-Identifier: Apache-2.0

public import SQLiteSwift

/// A validated embedding, stored as the BLOB that SQLite-Vector reads.
///
/// SQL cannot check float bits, and SQLite-Vector validates only query vectors, so
/// embeddings are checked before they reach SQL: the element count, every element
/// finite, and for cosine columns a non-zero norm. Bind ``sqliteValue`` like any
/// other value. This type is plain data and needs no trait.
public struct SQLiteEmbedding: Sendable, Hashable {
    /// The elements.
    public let values: [Float]

    /// Validates the count and that every element is finite.
    ///
    /// - Parameters:
    ///   - values: The elements.
    ///   - dimension: The expected number of elements.
    /// - Throws: `SQLiteError.Code.invalidArgument` naming the first problem.
    public init(_ values: [Float], dimension: Int) throws(SQLiteError) {
        try Self.check(values, dimension: dimension, nonZero: false) { reason throws(SQLiteError) in
            throw .invalidArgument("embedding: \(reason)")
        }
        self.values = values
    }

    /// Validates an embedding for a column: its dimension, finite elements, and a
    /// non-zero norm when the column uses ``SQLiteVectorColumn/Metric/cosine``.
    ///
    /// - Throws: `SQLiteError.Code.invalidArgument` naming the first problem.
    public init(_ values: [Float], for column: SQLiteVectorColumn) throws(SQLiteError) {
        try Self.check(values, dimension: column.dimension, nonZero: column.metric == .cosine) { reason throws(SQLiteError) in
            throw .invalidArgument("embedding for \(column.table).\(column.column): \(reason)")
        }
        self.values = values
    }

    /// Reads a stored embedding and validates its length and elements.
    ///
    /// - Throws: `SQLiteError.Code.invalidStoredValue` if the value is not a
    ///   BLOB of `4 × dimension` bytes with finite elements.
    public init(_ value: SQLiteValue, dimension: Int) throws(SQLiteError) {
        guard case .blob(let bytes) = value else {
            throw .invalidStoredValue(column: "embedding", reason: "expected a BLOB, found \(value.kind)")
        }
        guard dimension > 0, bytes.count == dimension * 4 else {
            throw .invalidStoredValue(
                column: "embedding", reason: "expected \(max(dimension, 0) * 4) bytes, found \(bytes.count)")
        }
        var values: [Float] = []
        values.reserveCapacity(dimension)
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            let bits = UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
            values.append(Float(bitPattern: bits))
        }
        try Self.check(values, dimension: dimension, nonZero: false) { reason throws(SQLiteError) in
            throw .invalidStoredValue(column: "embedding", reason: reason)
        }
        self.values = values
    }

    /// The number of elements.
    public var dimension: Int { values.count }

    /// The little-endian FLOAT32 BLOB, as SQLite-Vector stores it.
    public var sqliteValue: SQLiteValue {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(values.count * 4)
        for value in values {
            let bits = value.bitPattern
            bytes.append(UInt8(truncatingIfNeeded: bits))
            bytes.append(UInt8(truncatingIfNeeded: bits >> 8))
            bytes.append(UInt8(truncatingIfNeeded: bits >> 16))
            bytes.append(UInt8(truncatingIfNeeded: bits >> 24))
        }
        return .blob(bytes)
    }

    private static func check(
        _ values: [Float], dimension: Int, nonZero: Bool, fail: (String) throws(SQLiteError) -> Void
    ) throws(SQLiteError) {
        guard dimension > 0 else { return try fail("dimension must be at least 1") }
        guard values.count == dimension else {
            return try fail("expected \(dimension) elements, found \(values.count)")
        }
        var hasNonZero = false
        for (index, value) in values.enumerated() {
            guard value.isFinite else { return try fail("element \(index) is not finite (\(value))") }
            if value != 0 { hasNonZero = true }
        }
        if nonZero && !hasNonZero { try fail("a cosine embedding needs a non-zero norm") }
    }
}
