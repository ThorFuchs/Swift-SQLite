// SPDX-License-Identifier: Apache-2.0

import Testing

@testable import SQLiteSwiftSearch

@Suite("Search word matching")
struct SearchMatchingTests {
    @Test("Standard folding ignores case and Latin diacritics", arguments: [
        ("Café", "cafe"), ("cafe\u{301}", "cafe"), ("STRASSE", "strasse"), ("Straße", "strasse"), ("ẞ", "ss"),
        ("Ærø", "aero"), ("Œuvre", "oeuvre"), ("Łódź", "lodz"), ("İ", "i"), ("Việt", "viet"), ("Mueller", "mueller"),
        ("Žižek", "zizek"), ("Ελλάδα", "ελλάδα"), ("日本", "日本"), ("", ""),
    ])
    func standard(word: String, folded: String) {
        #expect(SearchFolding.standard.fold(word) == folded)
    }

    @Test("German folding also joins the replacement spellings", arguments: [
        ("Müller", "muller"), ("Mueller", "muller"), ("Muller", "muller"), ("Mu\u{308}ller", "muller"),
        ("Haeuser", "hauser"), ("Häuser", "hauser"), ("schoen", "schon"), ("Uebung", "ubung"), ("Übung", "ubung"),
        ("Steuer", "steuer"), ("neue", "neue"), ("Quelle", "quelle"), ("Straße", "strasse"),
    ])
    func german(word: String, folded: String) {
        #expect(SearchFolding.german.fold(word) == folded)
    }

    /// The unbounded textbook version, as a reference.
    static func reference(_ a: [UInt32], _ b: [UInt32]) -> Int {
        var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in stride(from: 1, through: a.count, by: 1) {
            for j in stride(from: 1, through: b.count, by: 1) {
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1) }
            }
        }
        return d[a.count][b.count]
    }

    @Test("The bounded distance and the vocabulary scan agree with a reference")
    func distance() {
        var state: UInt64 = 7
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        func word() -> String { String((0..<(1 + next(10))).map { _ in Character(["a", "b", "c", "d"][next(4)]) }) }
        let terms = Array(Set((0..<400).map { _ in word() })).sorted()
        let vocabulary = SearchVocabulary(terms.map { (term: $0, rowCount: 1) })
        let tolerance = SearchTypoTolerance(minimumLengthForOne: 1, minimumLengthForTwo: 4)
        for _ in 0..<200 {
            let query = word()
            let letters = query.unicodeScalars.map(\.value)
            let limit = query.count >= 4 ? 2 : 1
            var comparison = EditDistance(letters, maximumOtherCount: 12)
            var expected: [String: Int] = [:]
            for term in terms {
                let other = term.unicodeScalars.map(\.value)
                let distance = Self.reference(letters, other)
                if distance <= limit { expected[term] = distance }
                #expect(comparison.distance(to: other, 0..<other.count, limit: limit) == (distance <= limit ? distance : nil))
            }
            let found = vocabulary.matches(for: query, tolerance: tolerance, limit: .max / 2)
            #expect(Dictionary(uniqueKeysWithValues: found.map { ($0.term, $0.distance) }) == expected)
        }
    }

    static let vocabulary = SearchVocabulary(
        [("datenbank", 9), ("datenbanken", 4), ("strasse", 2), ("straße", 5), ("müller", 3), ("haus", 7), ("maus", 8),
         ("2025", 1), ("2026", 1), ("rechnung", 1)].map { (term: $0.0, rowCount: $0.1) },
        folding: .german)

    @Test("Each kind of typing error is found", arguments: ["datenbnak", "datenbak", "datenbankk", "datenbamk", "adtenbnak"])
    func errors(word: String) {
        #expect(Self.vocabulary.matches(for: word).first?.term == "datenbank")
    }

    @Test("Spellings come first and are never cut off; order is distance, rows, word")
    func order() {
        #expect(Self.vocabulary.matches(for: "Strasse", limit: 0).map(\.term) == ["straße", "strasse"])
        #expect(Self.vocabulary.matches(for: "Mueller").map(\.distance) == [0])
        #expect(Self.vocabulary.matches(for: "laus").map(\.term) == ["maus", "haus"])
        #expect(Self.vocabulary.matches(for: "laus", limit: 1).map(\.term) == ["maus"])
    }

    @Test("Numbers and short words tolerate no error; empty input finds nothing")
    func strict() {
        #expect(Self.vocabulary.matches(for: "2025").map(\.term) == ["2025"])
        #expect(Self.vocabulary.matches(for: "2027").isEmpty)
        #expect(Self.vocabulary.matches(for: "hau").isEmpty)
        #expect(Self.vocabulary.matches(for: "laus", tolerance: .none).isEmpty)
        #expect(Self.vocabulary.matches(for: "").isEmpty)
        #expect(Self.vocabulary.matches(for: String(repeating: "x", count: 10_000)).isEmpty)
        #expect(SearchVocabulary([]).matches(for: "haus").isEmpty)
    }

    @Test("A text becomes quoted words joined by AND")
    func expressions() {
        let plain = SearchQuery("haus AND \"maus*\" (", vocabulary: SearchVocabulary([]))
        #expect(plain.words == ["haus", "AND", "maus"])
        #expect(plain.exactExpression == #""haus" AND "AND" AND "maus""#)
        #expect(plain.correctedExpression == nil)
        let query = SearchQuery("Strasse rechnug", vocabulary: Self.vocabulary, completesLastWord: true)
        #expect(query.exactExpression == #"("Strasse" OR "straße" OR "strasse") AND "rechnug" *"#)
        #expect(query.correctedExpression == #"("Strasse" OR "straße" OR "strasse") AND ("rechnug" * OR "rechnung")"#)
        #expect(SearchQuery(" -*\" ", vocabulary: Self.vocabulary).exactExpression == nil)
    }
}
