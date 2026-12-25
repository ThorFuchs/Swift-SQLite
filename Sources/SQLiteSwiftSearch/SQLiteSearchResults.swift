// SPDX-License-Identifier: Apache-2.0

#if canImport(Darwin)
public import Foundation
#endif

/// The hits of a search, best first, and suggestions for the search field.
///
/// Everything comes from one snapshot of the database.
public struct SQLiteSearchResults<Item: Sendable>: Sendable, RandomAccessCollection {
    /// The hits, best first.
    public var hits: [SQLiteSearchHit<Item>]
    /// Better or longer search texts, best first. See
    /// ``SQLiteSearchRequest/suggestionLimit``.
    public var suggestions: [SQLiteSearchSuggestion]

    /// The position of the best hit.
    public var startIndex: Int { hits.startIndex }
    /// The position after the last hit.
    public var endIndex: Int { hits.endIndex }
    /// The hit at a position.
    public subscript(position: Int) -> SQLiteSearchHit<Item> { hits[position] }
}

extension SQLiteSearchResults: Equatable where Item: Equatable {}
extension SQLiteSearchResults: Hashable where Item: Hashable {}

/// One row found by a search.
public struct SQLiteSearchHit<Item: Sendable>: Sendable, Identifiable {
    /// How a row was found. Closer matches are smaller.
    public enum Match: Int, Sendable, Hashable, Comparable, CaseIterable {
        /// Every word occurs as typed or in another spelling.
        case word
        /// A word is the beginning of a longer one.
        case beginning
        /// A word is part of a longer one.
        case part
        /// A typing error was corrected.
        case corrected
        /// Only the meaning is similar.
        case meaning

        public static func < (lhs: Match, rhs: Match) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// The row ID in the source table.
    public var id: Int64
    /// The row, in the form that was asked for.
    public var item: Item
    /// How the row was found.
    public var match: Match
    /// The passage that matches best, when
    /// ``SQLiteSearchRequest/snippetLength`` asks for it. `nil` for a row found only by
    /// its meaning.
    public var snippet: SQLiteSearchSnippet?
}

extension SQLiteSearchHit: Equatable where Item: Equatable {}
extension SQLiteSearchHit: Hashable where Item: Hashable {}

/// A passage of a row with the matching words marked.
public struct SQLiteSearchSnippet: Sendable, Hashable {
    /// The passage. `…` stands for text left out at either end.
    public let text: String
    /// Where the matching words are in ``text``.
    public let highlights: [Range<String.Index>]

    static let open: Unicode.Scalar = "\u{2}"
    static let close: Unicode.Scalar = "\u{3}"

    /// Reads a passage in which control characters mark the matches.
    init(marked: String) {
        var text = ""
        var bounds: [(Int, Int)] = []
        var start: Int?
        for scalar in marked.unicodeScalars {
            switch scalar {
            case Self.open: start = text.utf8.count
            case Self.close:
                if let begin = start { bounds.append((begin, text.utf8.count)) }
                start = nil
            default: text.unicodeScalars.append(scalar)
            }
        }
        self.text = text
        highlights = bounds.map { begin, end in
            text.utf8.index(text.startIndex, offsetBy: begin)..<text.utf8.index(text.startIndex, offsetBy: end)
        }
    }

    #if canImport(Darwin)
    /// The passage with the matching words strongly emphasized. SwiftUI's `Text` shows
    /// them in bold. Apple platforms only; elsewhere use ``highlights``.
    public var attributed: AttributedString {
        var result = AttributedString()
        var position = text.startIndex
        for range in highlights {
            result += AttributedString(String(text[position..<range.lowerBound]))
            var match = AttributedString(String(text[range]))
            match.inlinePresentationIntent = .stronglyEmphasized
            result += match
            position = range.upperBound
        }
        return result + AttributedString(String(text[position...]))
    }
    #endif
}

/// A search text that a search field can offer.
///
/// Suggestions come from the words of the whole index. They ignore the request's filter,
/// so don't show them when the words themselves are confidential.
public struct SQLiteSearchSuggestion: Sendable, Hashable, Identifiable {
    /// What a suggestion does with the typed text.
    public enum Kind: Sendable, Hashable {
        /// Replaces words that don't occur by similar ones that do.
        case correction
        /// Completes the last word.
        case completion
    }

    /// The whole search text.
    public let text: String
    /// What the suggestion does with the typed text.
    public let kind: Kind

    /// The text; no two suggestions of a search have the same.
    public var id: String { text }
}
