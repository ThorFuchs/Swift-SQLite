// SPDX-License-Identifier: Apache-2.0

/// Bounded edit distance between folded words: inserting, deleting or replacing a
/// letter and swapping two neighbours each cost 1 (optimal string alignment).
///
/// The rows are kept between comparisons, so scanning a vocabulary allocates once.
struct EditDistance {
    private let word: [UInt32]
    private var beforePrevious: [Int]
    private var previous: [Int]
    private var current: [Int]

    init(_ word: [UInt32], maximumOtherCount: Int) {
        self.word = word
        beforePrevious = Array(repeating: 0, count: maximumOtherCount + 1)
        previous = beforePrevious
        current = beforePrevious
    }

    /// The distance to `letters[range]`, or `nil` when it is above `limit`.
    mutating func distance(to letters: [UInt32], _ range: Range<Int>, limit: Int) -> Int? {
        let count = range.count
        guard abs(word.count - count) <= limit else { return nil }
        for column in 0...count { previous[column] = column }
        for row in 0..<word.count {
            let letter = word[row]
            var smallest = row + 1
            current[0] = row + 1
            for column in 0..<count {
                let other = letters[range.lowerBound + column]
                var cost = previous[column] + (letter == other ? 0 : 1)
                cost = min(cost, previous[column + 1] + 1, current[column] + 1)
                if row > 0, column > 0, letter == letters[range.lowerBound + column - 1], word[row - 1] == other {
                    cost = min(cost, beforePrevious[column - 1] + 1)
                }
                current[column + 1] = cost
                smallest = min(smallest, cost)
            }
            // A swap reaches back two rows, so the previous row must be above the limit too.
            if smallest > limit, row == 0 || previous[0...count].allSatisfy({ $0 > limit }) { return nil }
            swap(&beforePrevious, &previous)
            swap(&previous, &current)
        }
        return previous[count] <= limit ? previous[count] : nil
    }
}
