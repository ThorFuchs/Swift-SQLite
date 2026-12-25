// SPDX-License-Identifier: Apache-2.0

/// The words of a search index, prepared for finding similar ones. An immutable snapshot.
struct SearchVocabulary: Sendable {
    /// An indexed word that resembles a search word.
    struct Match: Sendable, Hashable {
        var term: String
        /// Typing errors between the folded words. 0 is another spelling of the same word.
        var distance: Int
        var rowCount: Int
    }

    /// The indexed words that contain a search word.
    struct Containing: Sendable, Hashable {
        /// Words that begin with it, most frequent first.
        var beginnings: [String] = []
        /// Words that contain it elsewhere, most frequent first.
        var parts: [String] = []
    }

    let folding: SQLiteSearchFolding

    // Sorted by folded length. Entry i has the letters offsets[i]..<offsets[i + 1].
    private var terms: [String] = []
    private var rowCounts: [Int] = []
    private var masks: [UInt32] = []
    private var letters: [UInt32] = []
    private var offsets: [Int] = [0]
    // The first entry with at least this many letters.
    private var firstEntry: [Int] = []

    init(_ entries: some Sequence<(term: String, rowCount: Int)>, folding: SQLiteSearchFolding = .standard) {
        self.folding = folding
        let folded = entries.map { ($0.term, $0.rowCount, folding.scalars(of: $0.term)) }
            .sorted { ($0.2.count, $0.0) < ($1.2.count, $1.0) }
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

    var count: Int { terms.count }

    /// Similar words, closest first, then by the number of rows, then by the word itself.
    /// Other spellings of the same word (distance 0) don't count against `limit`.
    func matches(for word: String, tolerance: SQLiteSearchTypoTolerance?, limit: Int) -> [Match] {
        let scalars = folding.scalars(of: word)
        guard !scalars.isEmpty, !terms.isEmpty else { return [] }
        let errors = tolerance?.limit(for: scalars) ?? 0
        let query = scalars.map(\.value)
        let mask = Self.mask(query[...])
        let longest = firstEntry.count - 1
        let first = firstEntry[min(max(query.count - errors, 0), longest)]
        let end = firstEntry[min(query.count + errors + 1, longest)]
        var comparison = EditDistance(query, maximumOtherCount: query.count + errors)
        var found: [Match] = []
        // One error changes the set of letters by at most two.
        for entry in first..<max(first, end) where (masks[entry] ^ mask).nonzeroBitCount <= 2 * errors {
            if let distance = comparison.distance(to: letters, offsets[entry]..<offsets[entry + 1], limit: errors) {
                found.append(Match(term: terms[entry], distance: distance, rowCount: rowCounts[entry]))
            }
        }
        found.sort { ($0.distance, -$0.rowCount, $0.term) < ($1.distance, -$1.rowCount, $1.term) }
        let spellings = found.prefix { $0.distance == 0 }.count
        return Array(found.prefix(spellings + max(0, limit)))
    }

    /// Longer words that contain `word`, at most `limit` of each kind.
    ///
    /// A part inside a word needs three letters, or one in scripts written without spaces,
    /// where a whole phrase is indexed as one word.
    func containing(_ word: String, limit: Int) -> Containing {
        let scalars = folding.scalars(of: word)
        guard let firstScalar = scalars.first, !terms.isEmpty else { return Containing() }
        let query = scalars.map(\.value)
        let mask = Self.mask(query[...])
        let findsParts = query.count >= 3 || scalars.contains { $0.properties.generalCategory == .otherLetter }
        let start = firstEntry[min(query.count + 1, firstEntry.count - 1)]
        var beginnings: [Int] = []
        var parts: [Int] = []
        for entry in start..<terms.count where masks[entry] & mask == mask {
            let end = offsets[entry + 1] - query.count
            var position = offsets[entry]
            while position <= end {
                if letters[position] == firstScalar.value, matches(query, at: position) {
                    if position == offsets[entry] { beginnings.append(entry) } else { parts.append(entry) }
                    break
                }
                guard findsParts else { break }
                position += 1
            }
        }
        return Containing(beginnings: mostFrequent(beginnings, limit), parts: mostFrequent(parts, limit))
    }

    private func matches(_ query: [UInt32], at position: Int) -> Bool {
        for index in 1..<max(1, query.count) where letters[position + index] != query[index] { return false }
        return true
    }

    private func mostFrequent(_ entries: [Int], _ limit: Int) -> [String] {
        entries.sorted { (-rowCounts[$0], $0) < (-rowCounts[$1], $1) }
            .prefix(limit).map { terms[$0] }
    }

    private static func mask(_ letters: ArraySlice<UInt32>) -> UInt32 {
        letters.reduce(0) { $0 | 1 << ($1 & 31) }
    }
}
