// SPDX-License-Identifier: Apache-2.0

/// How many typing errors a search word may contain.
///
/// An error is one inserted, missing or wrong letter, or two swapped neighbours.
/// Short words tolerate fewer, because almost every short word is close to another.
/// Words with a digit tolerate none: `2025` is not a misspelled `2026`.
public struct SQLiteSearchTypoTolerance: Sendable, Hashable {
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
    public static let automatic = SQLiteSearchTypoTolerance(minimumLengthForOne: 4, minimumLengthForTwo: 8)

    func limit(for word: [Unicode.Scalar]) -> Int {
        if word.contains(where: { $0.properties.numericType != nil }) { return 0 }
        return word.count >= minimumLengthForTwo ? 2 : word.count >= minimumLengthForOne ? 1 : 0
    }
}
