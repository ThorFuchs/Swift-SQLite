// SPDX-License-Identifier: Apache-2.0

/// A search text as FTS5 expressions, one for each kind of match, and its suggestions.
struct SearchPlan: Sendable {
    /// Each expression also finds what the ones before it find. A kind that adds nothing
    /// is left out.
    private(set) var steps: [(match: SQLiteSearchHit<Int64>.Match, expression: String)] = []
    private(set) var suggestions: [SQLiteSearchSuggestion] = []

    /// The most indexed words that stand in for one search word, per kind of match. The
    /// most frequent ones win.
    static let alternativeLimit = 100
    static let correctionLimit = 5

    init(_ request: SQLiteSearchRequest, vocabulary: SearchVocabulary) {
        let ranges = Self.words(in: request.text)
        guard !ranges.isEmpty else { return }
        var alternatives: [[[String]]] = []  // per word, then per kind
        var corrected = request.text
        var needsCorrection = false
        var completions: [String] = []
        for (position, range) in ranges.enumerated().reversed() {
            let word = String(request.text[range])
            let similar = vocabulary.matches(
                for: word, tolerance: request.typoTolerance, limit: Self.correctionLimit)
            let containing = vocabulary.containing(word, limit: Self.alternativeLimit)
            let spellings = similar.filter { $0.distance == 0 }.map(\.term)
            let corrections = similar.filter { $0.distance > 0 }.map(\.term)
            alternatives.append([
                [Self.quoted(word)] + spellings.map(Self.quoted),
                request.matching.contains(.beginnings)
                    ? [Self.quoted(word) + " *"] + containing.beginnings.map(Self.quoted) : [],
                request.matching.contains(.parts) ? containing.parts.map(Self.quoted) : [],
                request.matching.contains(.typos)
                    // A corrected word finds what it would have found without the typing error.
                    ? corrections.map { Self.quoted($0) + (request.matching.contains(.beginnings) ? " *" : "") } : [],
            ])
            if spellings.isEmpty, containing.beginnings.isEmpty, let best = corrections.first {
                corrected.replaceSubrange(range, with: best)
                needsCorrection = true
            }
            if position == ranges.count - 1, range.upperBound == request.text.endIndex {
                completions = Self.completions(of: word, from: containing.beginnings, folding: vocabulary.folding)
            }
        }
        alternatives.reverse()
        for (kind, match) in [SQLiteSearchHit<Int64>.Match.word, .beginning, .part, .corrected].enumerated() {
            if kind > 0, alternatives.allSatisfy({ $0[kind].isEmpty }) { continue }
            let expression = alternatives.map { word in
                "(" + word[...kind].joined().joined(separator: " OR ") + ")"
            }.joined(separator: " AND ")
            steps.append((match, expression))
        }
        if needsCorrection { suggestions.append(SQLiteSearchSuggestion(text: corrected, kind: .correction)) }
        if let last = ranges.last, !completions.isEmpty {
            // The last word has completions, so only the words before it can be corrected.
            let count = request.text.unicodeScalars[last].count
            let before = String(corrected.unicodeScalars.dropLast(count))
            suggestions += completions.map { SQLiteSearchSuggestion(text: before + $0, kind: .completion) }
        }
        suggestions = Array(suggestions.prefix(request.suggestionLimit))
    }

    /// Offers each word in one spelling, if possible in the one the person began to type.
    private static func completions(
        of word: String, from terms: [String], folding: SQLiteSearchFolding
    ) -> [String] {
        let typed = word.lowercased()
        var result: [String] = []
        var positions: [[Unicode.Scalar]: Int] = [:]
        for term in terms {
            let folded = folding.scalars(of: term)
            if let position = positions[folded] {
                if !result[position].hasPrefix(typed), term.hasPrefix(typed) { result[position] = term }
            } else {
                positions[folded] = result.count
                result.append(term)
            }
        }
        return result
    }

    /// Splits like FTS5's `unicode61` tokenizer: letters, marks, numbers and private-use
    /// characters form words.
    static func words(in text: String) -> [Range<String.Index>] {
        text.unicodeScalars.split { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                .nonspacingMark, .spacingMark, .enclosingMark,
                .decimalNumber, .letterNumber, .otherNumber, .privateUse:
                false
            default: true
            }
        }.map { $0.startIndex..<$0.endIndex }
    }

    private static func quoted(_ term: String) -> String {
        var result = "\""
        for scalar in term.unicodeScalars {
            result.unicodeScalars.append(scalar)
            if scalar == "\"" { result.unicodeScalars.append(scalar) }
        }
        return result + "\""
    }
}
