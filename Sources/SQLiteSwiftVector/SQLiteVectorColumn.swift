// SPDX-License-Identifier: Apache-2.0

internal import SQLiteSwift

/// A column that stores embeddings and that SQLite-Vector searches.
///
/// Declare vector columns in ``SQLiteSwift/SQLiteConfiguration/vectorColumns``. The
/// table and column are created by an ordinary migration; SQLiteSwift only prepares
/// each connection to search them.
public struct SQLiteVectorColumn: Sendable, Hashable {
    /// How each element is stored.
    public enum Element: Sendable, Hashable {
        /// IEEE 754 single precision, little-endian, 4 bytes per element.
        case float32

        /// The bytes one element takes.
        public var byteCount: Int { 4 }

        var sqliteVectorName: String { "FLOAT32" }
    }

    /// How SQLite-Vector compares two vectors. Smaller distances rank first.
    public enum Metric: Sendable, Hashable {
        /// Cosine distance, `1 - cos(a, b)`. Zero vectors have no direction and are refused.
        case cosine
        /// Euclidean distance.
        case l2
        /// Negative dot product, so larger products rank first.
        case dot

        var sqliteVectorName: String {
            switch self {
            case .cosine: "COSINE"
            case .l2: "L2"
            case .dot: "DOT"
            }
        }
    }

    /// The table that holds the column.
    public var table: String
    /// The column that holds the embeddings, as BLOBs.
    public var column: String
    /// The number of elements in every embedding.
    public var dimension: Int
    /// How each element is stored.
    public var element: Element
    /// How vectors are compared.
    public var metric: Metric

    /// Declares a vector column.
    ///
    /// - Parameters:
    ///   - table: The table that holds the column.
    ///   - column: The column that holds the embeddings.
    ///   - dimension: The number of elements in every embedding, at least 1.
    ///   - element: How each element is stored.
    ///   - metric: How vectors are compared.
    public init(table: String, column: String, dimension: Int, element: Element = .float32, metric: Metric = .cosine) {
        self.table = table
        self.column = column
        self.dimension = dimension
        self.element = element
        self.metric = metric
    }

    /// The bytes one stored embedding takes, for a `CHECK (length(column) = …)` guard.
    public var byteCount: Int { dimension * element.byteCount }

    /// The statement that prepares one connection to search this column.
    func initializeStatement() throws(SQLiteError) -> String {
        guard dimension > 0 else {
            throw .invalidConfiguration("vector column \(table).\(column): dimension must be at least 1")
        }
        for name in [table, column] where name.isEmpty || name.utf8.contains(0) {
            throw .invalidConfiguration("vector column names must be non-empty and contain no NUL")
        }
        let options = "type=\(element.sqliteVectorName),dimension=\(dimension),distance=\(metric.sqliteVectorName)"
        return "SELECT vector_init(\(Self.literal(table)), \(Self.literal(column)), \(Self.literal(options)))"
    }

    private static func literal(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }
}

extension String {
    fileprivate func replacingOccurrences(of target: Character, with replacement: String) -> String {
        var result = ""
        for character in self {
            if character == target { result += replacement } else { result.append(character) }
        }
        return result
    }
}
