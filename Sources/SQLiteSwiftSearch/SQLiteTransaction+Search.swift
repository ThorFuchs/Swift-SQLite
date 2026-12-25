// SPDX-License-Identifier: Apache-2.0

public import SQLiteSwift

/// A row found by ``SQLiteSwift/SQLiteTransaction/search(_:for:limit:)``.
public struct SQLiteSearchHit: Sendable, Hashable {
    /// The row in the full-text table.
    public var rowID: Int64
    /// Whether the row was found only by correcting typing errors.
    public var isCorrected: Bool
}

extension SQLiteTransaction {
    /// Creates the table that lists the words of a full-text index, for
    /// ``searchVocabulary(from:folding:)``. Run it once, in a migration or a write.
    ///
    /// The table is a view into the index (`fts5vocab`). It stores nothing and is always
    /// current.
    ///
    /// - Parameters:
    ///   - vocabularyTable: The name of the new table.
    ///   - searchTable: An FTS5 table in the main database, with the `unicode61` or
    ///     `ascii` tokenizer.
    public func createSearchVocabulary(
        _ vocabularyTable: SQLiteIdentifier, for searchTable: SQLiteIdentifier
    ) throws(SQLiteError) {
        try execute(
            "CREATE VIRTUAL TABLE \(vocabularyTable.quoted()) USING fts5vocab(\(searchTable.quoted()), 'row')")
    }

    /// Reads the words of a full-text index into memory.
    ///
    /// This reads the whole word list, so keep the result and read it again from time to
    /// time, for example after larger imports.
    ///
    /// - Parameters:
    ///   - vocabularyTable: A table made by ``createSearchVocabulary(_:for:)``.
    ///   - folding: The spellings that count as equal.
    public func searchVocabulary(
        from vocabularyTable: SQLiteIdentifier, folding: SearchFolding = .standard
    ) throws(SQLiteError) -> SearchVocabulary {
        var entries: [(term: String, rowCount: Int)] = []
        // In pages, so that the configured result limits don't bound the vocabulary.
        let page = 5_000
        let sql = "SELECT term, doc FROM \(try vocabularyTable.quoted()) WHERE term > ? ORDER BY term LIMIT \(page)"
        while true {
            let rows = try query(
                sql, [.text(entries.last?.term ?? "")], limits: SQLiteQueryLimits(maxRows: page))
            for row in rows { entries.append((term: try row.text(0), rowCount: Int(try row.integer(1)))) }
            if rows.count < page { break }
        }
        return SearchVocabulary(entries, folding: folding)
    }

    /// Searches a full-text table: first the rows that contain the words as typed or in
    /// another spelling, then the rows found by correcting typing errors.
    ///
    /// Each group is ordered by `bm25`, then by row ID.
    ///
    /// - Parameters:
    ///   - searchTable: The FTS5 table.
    ///   - searchQuery: What to search for.
    ///   - limit: The most rows to return.
    public func search(
        _ searchTable: SQLiteIdentifier, for searchQuery: SearchQuery, limit: Int = 50
    ) throws(SQLiteError) -> [SQLiteSearchHit] {
        guard limit > 0, let exact = searchQuery.exactExpression else { return [] }
        let table = try searchTable.quoted()
        let sql = "SELECT rowid FROM \(table) WHERE \(table) MATCH ?1 ORDER BY bm25(\(table)), rowid LIMIT ?2"
        var hits: [SQLiteSearchHit] = []
        for row in try query(sql, [.text(exact), .integer(Int64(limit))], limits: SQLiteQueryLimits(maxRows: limit)) {
            hits.append(SQLiteSearchHit(rowID: try row.integer(0), isCorrected: false))
        }
        guard hits.count < limit, let corrected = searchQuery.correctedExpression else { return hits }
        // Every exact hit is known here, so the statement can leave them out itself.
        let remaining = """
            SELECT rowid FROM \(table) WHERE \(table) MATCH ?1
            AND rowid NOT IN (SELECT rowid FROM \(table) WHERE \(table) MATCH ?3)
            ORDER BY bm25(\(table)), rowid LIMIT ?2
            """
        let bindings: [SQLiteValue] = [.text(corrected), .integer(Int64(limit - hits.count)), .text(exact)]
        for row in try query(remaining, bindings, limits: SQLiteQueryLimits(maxRows: limit)) {
            hits.append(SQLiteSearchHit(rowID: try row.integer(0), isCorrected: true))
        }
        return hits
    }
}
