// SPDX-License-Identifier: Apache-2.0

public import SQLiteSwift
public import SQLiteSwiftVector

/// What to search for.
///
/// A string literal is a request with the default options:
///
/// ```swift
/// var request: SQLiteSearchRequest = "datenbnak"
/// request.filter = .equals("status", "published")
/// request.suggestionLimit = 5
/// ```
///
/// Every word of ``text`` must occur in a row. Punctuation and operators have no special
/// meaning, so any text a person types is safe.
public struct SQLiteSearchRequest: Sendable, Hashable, ExpressibleByStringLiteral {
    /// Ways to find a word beyond its own spellings.
    public struct Matching: OptionSet, Sendable, Hashable {
        /// The bits of the options.
        public let rawValue: Int
        /// Creates a set of options from its bits.
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// Longer words that begin with a search word: `daten` finds `Datenbank`.
        public static let beginnings = Matching(rawValue: 1 << 0)
        /// Longer words that contain a search word of three or more letters: `verbindung`
        /// finds `Datenbankverbindung`.
        public static let parts = Matching(rawValue: 1 << 1)
        /// Words that differ by typing errors: `datenbnak` finds `Datenbank`.
        public static let typos = Matching(rawValue: 1 << 2)
        /// All of them.
        public static let all: Matching = [.beginnings, .parts, .typos]
    }

    /// The text a person typed.
    public var text: String
    /// The condition every hit meets, on columns of the source table.
    public var filter: SQLitePredicate?
    /// The meaning to search for, from the model that made the stored embeddings. Its
    /// nearest rows are combined with the text matches.
    public var embedding: SQLiteEmbedding?
    /// The largest distance of a row found by ``embedding``. Without it the nearest rows
    /// are found however far they are.
    public var maximumDistance: Double?
    /// The ways to find a word beyond its own spellings.
    public var matching: Matching = .all
    /// How many typing errors a word may contain.
    public var typoTolerance: SQLiteSearchTypoTolerance = .automatic
    /// The most hits to return.
    public var limit: Int
    /// How many of the best hits to skip, for further pages.
    public var offset = 0
    /// The length of ``SQLiteSearchHit/snippet`` in words, 1 to 64, or `nil` for none.
    public var snippetLength: Int?
    /// The most suggestions to return.
    public var suggestionLimit = 0

    /// Creates a request.
    ///
    /// - Parameters:
    ///   - text: The text a person typed.
    ///   - filter: The condition every hit meets, on columns of the source table.
    ///   - embedding: The meaning to search for.
    ///   - limit: The most hits to return.
    public init(
        _ text: String, filter: SQLitePredicate? = nil, embedding: SQLiteEmbedding? = nil, limit: Int = 20
    ) {
        self.text = text
        self.filter = filter
        self.embedding = embedding
        self.limit = limit
    }

    /// Creates a request with the default options.
    public init(stringLiteral value: String) {
        self.init(value)
    }

    func validate() throws(SQLiteError) {
        guard limit > 0, offset >= 0, suggestionLimit >= 0, limit <= 10_000, offset <= 100_000 else {
            throw .invalidArgument("search: limit must be 1...10000, offset 0...100000 and suggestionLimit 0 or more")
        }
        if let snippetLength, !(1...64).contains(snippetLength) {
            throw .invalidArgument("search: snippetLength must be 1...64")
        }
    }
}
