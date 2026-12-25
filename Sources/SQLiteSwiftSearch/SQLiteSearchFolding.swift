// SPDX-License-Identifier: Apache-2.0

/// Which spellings of a word count as the same word.
///
/// Folding never changes the database or its index. It only decides which indexed
/// words a search word is compared with.
public enum SQLiteSearchFolding: Sendable, Hashable {
    /// Ignores case and the diacritics of Latin letters: `Café` equals `cafe`.
    /// `ß` equals `ss`, `æ` equals `ae` and `œ` equals `oe`.
    case standard

    /// Like ``standard``, and also accepts the German replacement spellings: `Müller`,
    /// `Mueller` and `Muller` are equal.
    ///
    /// `ae` and `oe` fold to `a` and `o`; `ue` folds to `u` unless it follows a vowel or
    /// `q`, so `Steuer`, `neue` and `Quelle` keep their letters. A few different words
    /// become equal this way, for example `Poet` and `Pot`.
    case german

    /// The folded form of a word, for tests.
    func fold(_ word: String) -> String {
        var result = String.UnicodeScalarView()
        result.append(contentsOf: scalars(of: word))
        return String(result)
    }

    func scalars(of word: String) -> [Unicode.Scalar] {
        var folded: [Unicode.Scalar] = []
        folded.reserveCapacity(word.utf8.count)
        for scalar in word.unicodeScalars {
            if scalar.isASCII {
                let value = scalar.value
                folded.append((0x41...0x5A).contains(value) ? Unicode.Scalar(UInt8(value + 0x20)) : scalar)
            } else {
                for lowered in scalar.properties.lowercaseMapping.unicodeScalars {
                    Self.appendBase(of: lowered, to: &folded)
                }
            }
        }
        return self == .german ? Self.withoutReplacementSpellings(folded) : folded
    }

    private static func appendBase(of scalar: Unicode.Scalar, to result: inout [Unicode.Scalar]) {
        switch scalar {
        case "\u{300}"..."\u{36F}": return  // combining marks of a decomposed letter
        case "ß": result += ["s", "s"]
        case "æ": result += ["a", "e"]
        case "œ": result += ["o", "e"]
        case "\u{C0}"..."\u{24F}", "\u{1E00}"..."\u{1EFF}":
            // "LATIN SMALL LETTER U WITH DIAERESIS" names its base letter.
            let prefix = "LATIN SMALL LETTER "
            if let name = scalar.properties.name, name.hasPrefix(prefix) {
                let rest = name.dropFirst(prefix.count).unicodeScalars
                if let letter = rest.first, rest.dropFirst().starts(with: " WITH ".unicodeScalars),
                    let base = Unicode.Scalar(letter.value + 0x20)
                {
                    result.append(base)
                    return
                }
            }
            result.append(scalar)
        default: result.append(scalar)
        }
    }

    private static func withoutReplacementSpellings(_ word: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var result: [Unicode.Scalar] = []
        result.reserveCapacity(word.count)
        for (index, scalar) in word.enumerated() {
            if scalar == "e", index > 0 {
                switch word[index - 1] {
                case "a", "o": continue
                case "u":
                    let before: Unicode.Scalar? = index > 1 ? word[index - 2] : nil
                    if let before, "aeiouyq".unicodeScalars.contains(before) { break }
                    continue
                default: break
                }
            }
            result.append(scalar)
        }
        return result
    }
}
