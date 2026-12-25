// SPDX-License-Identifier: Apache-2.0

/// How many typing errors a search word may contain.
///
/// An error is one inserted, missing or wrong letter, or two swapped neighbours.
/// Short words tolerate fewer, because almost every short word is close to another.
/// Words with a digit tolerate none: `2025` is not a misspelled `2026`.
public struct SearchTypoTolerance: Sendable, Hashable {
    /// The shortest word, in folded letters, that may contain one error.
    public var minimumLengthForOne: Int
    /// The shortest word, in folded letters, that may contain two errors.
    public var minimumLengthForTwo: Int

    /// Creates a tolerance.
    ///
    /// - Parameters:
    ///   - minimumLengthForOne: The shortest word that may contain one error.
    ///   - minimumLengthForTwo: The shortest word that may contain two errors.
    public init(minimumLengthForOne: Int, minimumLengthForTwo: Int) {
        self.minimumLengthForOne = minimumLengthForOne
        self.minimumLengthForTwo = minimumLengthForTwo
    }

    /// One error from 4 letters, two from 8.
    public static let automatic = SearchTypoTolerance(minimumLengthForOne: 4, minimumLengthForTwo: 8)
    /// No errors. Folded spellings still match.
    public static let none = SearchTypoTolerance(minimumLengthForOne: .max, minimumLengthForTwo: .max)

    func limit(for word: [Unicode.Scalar]) -> Int {
        if word.contains(where: { $0.properties.numericType != nil }) { return 0 }
        return word.count >= minimumLengthForTwo ? 2 : word.count >= minimumLengthForOne ? 1 : 0
    }
}

/// An indexed word that resembles a search word.
public struct SearchTermMatch: Sendable, Hashable {
    /// The word as the index stores it.
    public var term: String
    /// The number of typing errors between the folded words. 0 is another spelling of
    /// the same word.
    public var distance: Int
    /// The number of rows that contain the word.
    public var rowCount: Int
}

/// The words of a full-text index, prepared for finding similar ones.
///
/// A vocabulary is an immutable snapshot. It is safe to share between tasks, and
/// searching it doesn't touch the database.
public struct SearchVocabulary: Sendable {
    /// The spellings that count as equal.
    public let folding: SearchFolding

    // Sorted by folded length. Entry i has the letters offsets[i]..<offsets[i + 1].
    private var terms: [String] = []
    private var rowCounts: [Int] = []
    private var masks: [UInt32] = []
    private var letters: [UInt32] = []
    private var offsets: [Int] = [0]
    // The first entry with at least this many letters.
    private var firstEntry: [Int] = []

    /// Creates a vocabulary.
    ///
    /// - Parameters:
    ///   - entries: Each indexed word once, with the number of rows that contain it.
    ///   - folding: The spellings that count as equal.
    public init(_ entries: some Sequence<(term: String, rowCount: Int)>, folding: SearchFolding = .standard) {
        self.folding = folding
        let folded = entries.map { ($0.term, $0.rowCount, folding.scalars(of: $0.term)) }
            .sorted { $0.2.count < $1.2.count }
        for (term, rowCount, scalars) in folded {
            while firstEntry.count <= scalars.count { firstEntry.append(terms.count) }
            terms.append(term)
            rowCounts.append(rowCount)
            letters.append(contentsOf: scalars.lazy.map(\.value))
            offsets.append(letters.count)
            masks.append(Self.mask(letters[offsets[offsets.count - 2]...]))
        }
        firstEntry.append(terms.count)
    }

    /// The number of indexed words.
    public var count: Int { terms.count }

    /// The indexed words that resemble a search word, closest first, then by the number
    /// of rows, then by the word itself.
    ///
    /// - Parameters:
    ///   - word: One search word.
    ///   - tolerance: How many typing errors the word may contain.
    ///   - limit: The most misspelled candidates to return. Other spellings of the same
    ///     word (distance 0) are always returned and don't count.
    public func matches(
        for word: String, tolerance: SearchTypoTolerance = .automatic, limit: Int = 5
    ) -> [SearchTermMatch] {
        let scalars = folding.scalars(of: word)
        guard !scalars.isEmpty, !terms.isEmpty else { return [] }
        let errors = tolerance.limit(for: scalars)
        let query = scalars.map(\.value)
        let mask = Self.mask(query[...])
        let longest = firstEntry.count - 1
        let first = firstEntry[min(max(query.count - errors, 0), longest)]
        let end = firstEntry[min(query.count + errors + 1, longest)]
        var comparison = EditDistance(query, maximumOtherCount: query.count + errors)
        var found: [SearchTermMatch] = []
        // One error changes the set of letters by at most two.
        for entry in first..<max(first, end) where (masks[entry] ^ mask).nonzeroBitCount <= 2 * errors {
            if let distance = comparison.distance(to: letters, offsets[entry]..<offsets[entry + 1], limit: errors) {
                found.append(SearchTermMatch(term: terms[entry], distance: distance, rowCount: rowCounts[entry]))
            }
        }
        found.sort {
            ($0.distance, -$0.rowCount, $0.term) < ($1.distance, -$1.rowCount, $1.term)
        }
        let spellings = found.prefix { $0.distance == 0 }.count
        return Array(found.prefix(spellings + max(0, limit)))
    }

    private static func mask(_ letters: ArraySlice<UInt32>) -> UInt32 {
        letters.reduce(0) { $0 | 1 << ($1 & 31) }
    }
}
