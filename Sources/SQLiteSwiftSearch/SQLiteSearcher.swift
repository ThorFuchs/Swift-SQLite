// SPDX-License-Identifier: Apache-2.0

internal import SQLiteSwiftVector
public import Foundation
public import SQLiteSwift
public import SQLiteSwiftModels

/// Searches one index.
///
/// Create one searcher per index and keep it: it holds the index's words in memory.
///
/// ```swift
/// let searcher = SQLiteSearcher(database, index: articles)
///
/// let results = try await searcher.search("datenbnak", as: Article.self,
///                                         where: #Predicate { $0.status == "published" })
/// for hit in results { print(hit.item.title, hit.match) }
/// ```
///
/// Hits are ordered by how closely the words match (see ``SQLiteSearchHit/Match``), then
/// by FTS5's `bm25` relevance, then by row ID. With an
/// ``SQLiteSearchRequest/embedding`` this order and the order by distance are combined by
/// reciprocal rank fusion.
///
/// To search while a person types, cancel the previous task when the text changes.
public actor SQLiteSearcher {
    /// The index that is searched.
    public nonisolated let index: SQLiteSearchIndex
    private let database: SQLiteDatabase
    private let vocabularyLifetime: Duration
    private var cached: CachedVocabulary?

    /// Creates a searcher. It reads nothing until ``prepare()`` or the first search.
    ///
    /// - Parameters:
    ///   - database: The database with the index.
    ///   - index: The index, as it was created.
    ///   - vocabularyLifetime: How long the index's words are kept after the index
    ///     changed. Until they are read again, words that are new to the index are found
    ///     as typed, by their beginning and by their meaning, but not by a part or with a
    ///     typing error. Unchanged words are never read again.
    public init(_ database: SQLiteDatabase, index: SQLiteSearchIndex, vocabularyLifetime: Duration = .seconds(10)) {
        self.database = database
        self.index = index
        self.vocabularyLifetime = vocabularyLifetime
    }

    /// Reads the index's words, so that the first search is as fast as the next ones.
    /// Call it when a search field appears.
    public func prepare() async throws(SQLiteError) {
        let (index, cached, lifetime) = (index, cached, vocabularyLifetime)
        store(try await database.read { tx throws(SQLiteError) in
            try CachedVocabulary.current(cached, of: index, lifetime: lifetime, in: tx)
        })
    }

    /// Searches and returns the row IDs of the hits.
    public func search(_ request: SQLiteSearchRequest) async throws(SQLiteError) -> SQLiteSearchResults<Int64> {
        try await run(request) { _, id throws(SQLiteError) in id }
    }

    /// Searches and reads columns of the hits from the source table.
    ///
    /// - Parameters:
    ///   - request: What to search for.
    ///   - columns: The columns to read, in the order `item` finds them.
    ///   - item: Makes a value from the columns of one hit.
    public func search<Item: Sendable>(
        _ request: SQLiteSearchRequest, columns: [SQLiteIdentifier],
        item: @escaping @Sendable (SQLiteRow) throws(SQLiteError) -> Item
    ) async throws(SQLiteError) -> SQLiteSearchResults<Item> {
        guard !columns.isEmpty else { throw .invalidArgument("search: columns must not be empty") }
        var names: [String] = []
        for column in columns { names.append(try column.quoted()) }
        let sql = "SELECT \(names.joined(separator: ", ")) FROM \(try index.table.quoted()) WHERE \(try index.rowID.quoted()) = ?"
        let index = index
        return try await run(request) { tx, id throws(SQLiteError) in
            guard let row = try tx.queryOne(sql, [.integer(id)]) else { throw Self.missingRow(id, in: index) }
            return try item(row)
        }
    }

    /// Searches and returns the hits as records.
    ///
    /// - Parameters:
    ///   - request: What to search for.
    ///   - type: The record type. Its table must be the index's source table.
    public func search<Record: SQLiteRecord>(
        _ request: SQLiteSearchRequest, as type: Record.Type
    ) async throws(SQLiteError) -> SQLiteSearchResults<Record> {
        guard Record.descriptor.table == index.table else {
            throw .invalidArgument("search: \(Record.self) is stored in \(Record.descriptor.table), the index covers \(index.table)")
        }
        let sql = "SELECT * FROM \(try index.table.quoted()) WHERE \(try index.rowID.quoted()) = ?"
        let index = index
        return try await run(request) { tx, id throws(SQLiteError) in
            guard let record = try tx.fetchAll(Record.self, sql: sql, [.integer(id)]).first else {
                throw Self.missingRow(id, in: index)
            }
            return record.value
        }
    }

    /// Searches and returns the hits as records that meet a predicate.
    ///
    /// - Parameters:
    ///   - request: What to search for. Its ``SQLiteSearchRequest/filter`` applies too.
    ///   - type: The record type. Its table must be the index's source table.
    ///   - predicate: The condition, written with Foundation's `#Predicate`.
    public func search<Record: SQLiteFilterableRecord>(
        _ request: SQLiteSearchRequest, as type: Record.Type, where predicate: Predicate<Record>
    ) async throws(SQLiteError) -> SQLiteSearchResults<Record> {
        var request = request
        let condition = try SQLitePredicate(predicate)
        request.filter = request.filter.map { .and([$0, condition]) } ?? condition
        return try await search(request, as: type)
    }

    private func run<Item: Sendable>(
        _ request: SQLiteSearchRequest,
        item: @escaping @Sendable (SQLiteTransaction, Int64) throws(SQLiteError) -> Item
    ) async throws(SQLiteError) -> SQLiteSearchResults<Item> {
        try index.validate()
        try request.validate()
        let (index, cached, lifetime) = (index, cached, vocabularyLifetime)
        let (results, vocabulary) = try await database.read { tx throws(SQLiteError) in
            let vocabulary = try CachedVocabulary.current(cached, of: index, lifetime: lifetime, in: tx)
            let plan = SearchPlan(request, vocabulary: vocabulary.words)
            let search = SearchExecution(index: index, request: request, plan: plan)
            var hits: [SQLiteSearchHit<Item>] = []
            for hit in try search.hits(in: tx) {
                hits.append(SQLiteSearchHit(
                    id: hit.id, item: try item(tx, hit.id), match: .init(rawValue: hit.match.rawValue) ?? .meaning,
                    snippet: hit.snippet))
            }
            return (SQLiteSearchResults(hits: hits, suggestions: plan.suggestions), vocabulary)
        }
        store(vocabulary)
        return results
    }

    /// Searches overlap, so an older snapshot may arrive last.
    private func store(_ vocabulary: CachedVocabulary) {
        if let cached, cached.readAt > vocabulary.readAt { return }
        cached = vocabulary
    }

    private static func missingRow(_ id: Int64, in index: SQLiteSearchIndex) -> SQLiteError {
        .schemaMismatch(
            setting: "search index \(index.name)", expected: "row \(id) in \(index.table)",
            actual: "missing; rebuild the index")
    }
}

/// The words of an index and the state of the index they were read at.
struct CachedVocabulary: Sendable {
    let words: SearchVocabulary
    let stamp: [SQLiteValue]
    let readAt: ContinuousClock.Instant

    static func current(
        _ cached: CachedVocabulary?, of index: SQLiteSearchIndex, lifetime: Duration, in tx: SQLiteTransaction
    ) throws(SQLiteError) -> CachedVocabulary {
        let now = ContinuousClock.now
        if let cached, now - cached.readAt < lifetime { return cached }
        // FTS5 keeps its row counts and its list of segments in these two rows. Every
        // commit that changes the index changes at least one of them.
        let data = try SQLiteIdentifier(index.name.name + "_data").quoted()
        let stamp = try tx.query("SELECT block FROM \(data) WHERE id IN (1, 10) ORDER BY id").map { $0[0] }
        if let cached, cached.stamp == stamp {
            return CachedVocabulary(words: cached.words, stamp: stamp, readAt: now)
        }
        var entries: [(term: String, rowCount: Int)] = []
        // In pages, so that the configured result limits don't bound the vocabulary.
        let page = 5_000
        let sql = "SELECT term, doc FROM \(try index.words.quoted()) WHERE term > ? ORDER BY term LIMIT \(page)"
        while true {
            let rows = try tx.query(sql, [.text(entries.last?.term ?? "")], limits: SQLiteQueryLimits(maxRows: page))
            for row in rows { entries.append((term: try row.text(0), rowCount: Int(try row.integer(1)))) }
            if rows.count < page { break }
        }
        return CachedVocabulary(words: SearchVocabulary(entries, folding: index.folding), stamp: stamp, readAt: now)
    }
}
