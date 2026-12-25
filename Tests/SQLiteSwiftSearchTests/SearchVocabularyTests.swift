// SPDX-License-Identifier: Apache-2.0


#if canImport(Darwin)
import Foundation
#endif
import Testing

@testable import SQLiteSwiftSearch

@Suite("Search words")
struct SearchVocabularyTests {
    @Test("Standard folding ignores case and Latin diacritics", arguments: [
        ("Café", "cafe"), ("cafe\u{301}", "cafe"), ("STRASSE", "strasse"), ("Straße", "strasse"), ("ẞ", "ss"),
        ("Ærø", "aero"), ("Œuvre", "oeuvre"), ("Łódź", "lodz"), ("İ", "i"), ("Việt", "viet"), ("Mueller", "mueller"),
        ("Žižek", "zizek"), ("Ελλάδα", "ελλάδα"), ("日本", "日本"), ("", ""),
    ])
    func standard(word: String, folded: String) {
        #expect(SQLiteSearchFolding.standard.fold(word) == folded)
    }

    @Test("German folding also joins the replacement spellings", arguments: [
        ("Müller", "muller"), ("Mueller", "muller"), ("Muller", "muller"), ("Mu\u{308}ller", "muller"),
        ("Haeuser", "hauser"), ("Häuser", "hauser"), ("schoen", "schon"), ("Uebung", "ubung"), ("Übung", "ubung"),
        ("Steuer", "steuer"), ("neue", "neue"), ("Quelle", "quelle"), ("Straße", "strasse"),
    ])
    func german(word: String, folded: String) {
        #expect(SQLiteSearchFolding.german.fold(word) == folded)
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
        let tolerance = SQLiteSearchTypoTolerance(minimumLengthForOne: 1, minimumLengthForTwo: 4)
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

    func matches(_ word: String, limit: Int = 5) -> [SearchVocabulary.Match] {
        Self.vocabulary.matches(for: word, tolerance: .automatic, limit: limit)
    }

    @Test("Each kind of typing error is found", arguments: ["datenbnak", "datenbak", "datenbankk", "datenbamk", "adtenbnak"])
    func errors(word: String) {
        #expect(matches(word).first?.term == "datenbank")
    }

    @Test("Spellings come first and are never cut off; order is distance, rows, word")
    func order() {
        #expect(matches("Strasse", limit: 0).map(\.term) == ["straße", "strasse"])
        #expect(matches("Mueller").map(\.distance) == [0])
        #expect(matches("laus").map(\.term) == ["maus", "haus"])
        #expect(matches("laus", limit: 1).map(\.term) == ["maus"])
    }

    @Test("Numbers and short words tolerate no error; empty input finds nothing")
    func strict() {
        #expect(matches("2025").map(\.term) == ["2025"])
        for word in ["2027", "hau", "", String(repeating: "x", count: 10_000)] { #expect(matches(word).isEmpty) }
        #expect(Self.vocabulary.matches(for: "laus", tolerance: nil, limit: 5).isEmpty)
        #expect(SearchVocabulary([]).matches(for: "haus", tolerance: .automatic, limit: 5).isEmpty)
        #expect(SearchVocabulary([]).containing("haus", limit: 5) == .init())
    }

    @Test("Beginnings and parts are found in folded form, most frequent first")
    func containing() {
        #expect(Self.vocabulary.containing("Daten", limit: 9).beginnings == ["datenbank", "datenbanken"])
        #expect(Self.vocabulary.containing("Daten", limit: 1).beginnings == ["datenbank"])
        #expect(Self.vocabulary.containing("bank", limit: 9) == .init(parts: ["datenbank", "datenbanken"]))
        #expect(Self.vocabulary.containing("rasse", limit: 9).parts == ["straße", "strasse"])
        #expect(Self.vocabulary.containing("STRASS", limit: 9).beginnings == ["straße", "strasse"])
        #expect(Self.vocabulary.containing("aus", limit: 9).parts == ["maus", "haus"])
        // A whole word isn't part of itself, and two letters are too few for a part.
        #expect(Self.vocabulary.containing("haus", limit: 9) == .init())
        #expect(Self.vocabulary.containing("us", limit: 9) == .init())
        let japanese = SearchVocabulary([(term: "東京都庁", rowCount: 1)])
        #expect(japanese.containing("都", limit: 9).parts == ["東京都庁"])
    }

    @Test("A text becomes quoted words joined by AND, one expression per kind of match")
    func plan() {
        func plan(_ text: String, _ change: (inout SQLiteSearchRequest) -> Void = { _ in }) -> SearchPlan {
            var request = SQLiteSearchRequest(text)
            change(&request)
            return SearchPlan(request, vocabulary: Self.vocabulary)
        }
        let operators = plan(#"xx AND "yy*" ("#) { $0.matching = [] }
        #expect(operators.steps.map(\.expression) == [#"("xx") AND ("AND") AND ("yy")"#])
        #expect(plan(" -*\" ").steps.isEmpty)
        let steps = plan("Strasse rechnug").steps
        #expect(steps.map(\.match) == [.word, .beginning, .corrected])
        #expect(steps[0].expression == #"("Strasse" OR "straße" OR "strasse") AND ("rechnug")"#)
        #expect(steps[2].expression.hasSuffix(#"AND ("rechnug" OR "rechnug" * OR "rechnung" *)"#))

        let suggest: (inout SQLiteSearchRequest) -> Void = { $0.suggestionLimit = 9 }
        #expect(plan("Haus, datenbnak!", suggest).suggestions == [.init(text: "Haus, datenbank!", kind: .correction)])
        #expect(plan("Haus daten", suggest).suggestions == [
            .init(text: "Haus datenbank", kind: .completion), .init(text: "Haus datenbanken", kind: .completion),
        ])
        #expect(plan("rechnug stras", { $0.suggestionLimit = 2 }).suggestions == [
            .init(text: "rechnung stras", kind: .correction), .init(text: "rechnung strasse", kind: .completion),
        ])
        #expect(plan("daten ", suggest).suggestions.isEmpty)
        #expect(plan("haus", suggest).suggestions.isEmpty)
        #expect(plan("daten").suggestions.isEmpty)
    }

    @Test("A snippet turns marks into ranges")
    func snippet() {
        let snippet = SQLiteSearchSnippet(marked: "…die \u{2}Straße\u{3} und \u{2}é\u{3}")
        #expect(snippet.text == "…die Straße und é")
        #expect(snippet.highlights.map { String(snippet.text[$0]) } == ["Straße", "é"])
        #if canImport(Darwin)
        let bold = snippet.attributed.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        #expect(bold.map { String(snippet.attributed[$0.range].characters) } == ["Straße", "é"])
        #endif
        #expect(SQLiteSearchSnippet(marked: "\u{3}a\u{2}b").highlights.isEmpty)
    }
}
