// SPDX-License-Identifier: Apache-2.0

/// What a person typed into a search field, as FTS5 `MATCH` expressions.
///
/// Every word must occur in a row. Punctuation and FTS5 operators in the text have no
/// special meaning, so any text is safe to search for.
public struct SearchQuery: Sendable, Hashable {
    /// The words of the text, in order.
    public let words: [String]
    /// Finds the words as typed and their other spellings, or `nil` for a text
    /// without words.
    public let exactExpression: String?
    /// Also finds the words with typing errors corrected. `nil` when that adds nothing.
    public let correctedExpression: String?

    /// Creates a query.
    ///
    /// - Parameters:
    ///   - text: What the person typed.
    ///   - vocabulary: The words of the index that is searched. An outdated vocabulary
    ///     misses only corrections to newer words: the words as typed are always part
    ///     of the query.
    ///   - tolerance: How many typing errors each word may contain.
    ///   - completesLastWord: Whether the last word may be the beginning of a word, for
    ///     searching while typing.
    public init(
        _ text: String, vocabulary: SearchVocabulary, tolerance: SearchTypoTolerance = .automatic,
        completesLastWord: Bool = false
    ) {
        words = Self.words(in: text)
        var exact: [String] = []
        var corrected: [String] = []
        for (index, word) in words.enumerated() {
            let typed = Self.quoted(word) + (completesLastWord && index == words.count - 1 ? " *" : "")
            let matches = vocabulary.matches(for: word, tolerance: tolerance)
            let spellings = matches.filter { $0.distance == 0 && $0.term != word }.map { Self.quoted($0.term) }
            let corrections = matches.filter { $0.distance > 0 }.map { Self.quoted($0.term) }
            exact.append(Self.anyOf([typed] + spellings))
            corrected.append(Self.anyOf([typed] + spellings + corrections))
        }
        exactExpression = exact.isEmpty ? nil : exact.joined(separator: " AND ")
        correctedExpression = corrected == exact ? nil : corrected.joined(separator: " AND ")
    }

    /// Splits like FTS5's `unicode61` tokenizer: letters, marks, numbers and private-use
    /// characters form words.
    static func words(in text: String) -> [String] {
        text.unicodeScalars.split { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                .nonspacingMark, .spacingMark, .enclosingMark,
                .decimalNumber, .letterNumber, .otherNumber, .privateUse:
                false
            default: true
            }
        }.map { String($0) }
    }

    private static func quoted(_ term: String) -> String {
        var result = "\""
        for scalar in term.unicodeScalars {
            result.unicodeScalars.append(scalar)
            if scalar == "\"" { result.unicodeScalars.append(scalar) }
        }
        return result + "\""
    }

    private static func anyOf(_ terms: [String]) -> String {
        terms.count == 1 ? terms[0] : "(" + terms.joined(separator: " OR ") + ")"
    }
}
