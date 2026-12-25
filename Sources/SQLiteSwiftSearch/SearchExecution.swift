// SPDX-License-Identifier: Apache-2.0

internal import SQLiteSwift
internal import SQLiteSwiftVector

/// Runs a plan in one read transaction.
struct SearchExecution {
    typealias Match = SQLiteSearchHit<Int64>.Match

    struct Hit {
        var id: Int64
        var match: Match
        var snippet: SQLiteSearchSnippet?
    }

    let index: SQLiteSearchIndex
    let request: SQLiteSearchRequest
    let plan: SearchPlan

    func hits(in tx: SQLiteTransaction) throws(SQLiteError) -> [Hit] {
        let end = request.offset + request.limit
        var ranked: [Hit]
        if let embedding = request.embedding {
            // Deep enough that a row on this page isn't missing from one of the lists.
            let depth = max(100, 2 * end)
            ranked = fuse(try textHits(depth, in: tx), try nearest(embedding, depth, in: tx))
        } else {
            ranked = try textHits(end, in: tx)
        }
        ranked = Array(ranked.dropFirst(request.offset).prefix(request.limit))
        if let length = request.snippetLength { try addSnippets(&ranked, length: length, in: tx) }
        return ranked
    }

    private func textHits(_ count: Int, in tx: SQLiteTransaction) throws(SQLiteError) -> [Hit] {
        let name = try index.name.quoted()
        let weights = index.fields.map { ", \($0.weight)" }.joined()
        let filter = try condition(rowID: "\(name).rowid")
        let sql = """
            SELECT rowid FROM \(name) WHERE \(name) MATCH ? \(filter.sql)
            ORDER BY bm25(\(name)\(weights)), rowid LIMIT ?
            """
        var hits: [Hit] = []
        var seen: Set<Int64> = []
        for step in plan.steps where hits.count < count {
            // Every step finds the earlier hits again, so read that many more.
            let limit = count + seen.count
            let bindings = [.text(step.expression)] + filter.bindings + [.integer(Int64(limit))]
            for row in try tx.query(sql, bindings, limits: SQLiteQueryLimits(maxRows: limit)) where hits.count < count {
                let id = try row.integer(0)
                if seen.insert(id).inserted { hits.append(Hit(id: id, match: step.match)) }
            }
        }
        return hits
    }

    private func nearest(_ embedding: SQLiteEmbedding, _ count: Int, in tx: SQLiteTransaction) throws(SQLiteError) -> [Hit] {
        guard let column = index.vectorColumn else {
            throw .invalidArgument("search: index \(index.name) has no vector column")
        }
        let checked = try SQLiteEmbedding(embedding.values, for: column)
        let filter = try condition(rowID: "v.rowid")
        // The scan streams every distance, so the filter applies before the limit.
        let sql = """
            SELECT v.rowid FROM vector_full_scan(?, ?, ?) AS v
            WHERE v.distance <= ? \(filter.sql) ORDER BY v.distance, v.rowid LIMIT ?
            """
        let bindings: [SQLiteValue] = [
            .text(column.table), .text(column.column), checked.sqliteValue,
            .real(request.maximumDistance ?? .infinity),
        ] + filter.bindings + [.integer(Int64(count))]
        return try tx.query(sql, bindings, limits: SQLiteQueryLimits(maxRows: count))
            .map { row throws(SQLiteError) in Hit(id: try row.integer(0), match: .meaning) }
    }

    /// Reciprocal rank fusion with the usual constant 60.
    private func fuse(_ text: [Hit], _ meaning: [Hit]) -> [Hit] {
        var scores: [Int64: Double] = [:]
        var hits: [Hit] = []
        for list in [text, meaning] {
            for (rank, hit) in list.enumerated() {
                if scores[hit.id] == nil { hits.append(hit) }
                scores[hit.id, default: 0] += 1 / Double(61 + rank)
            }
        }
        return hits.sorted { (-scores[$0.id, default: 0], $0.id) < (-scores[$1.id, default: 0], $1.id) }
    }

    /// The filter as a condition on one row of the source table. Its column names can't
    /// be mistaken for those of the index, because the inner table is resolved first.
    private func condition(rowID: String) throws(SQLiteError) -> (sql: String, bindings: [SQLiteValue]) {
        guard let filter = request.filter else { return ("", []) }
        let rendered = try filter.render()
        let table = try index.table.quoted()
        return ("AND EXISTS (SELECT 1 FROM \(table) WHERE \(table).\(try index.rowID.quoted()) = \(rowID) AND \(rendered.sql))",
                rendered.bindings)
    }

    /// Only for the hits that are returned: a common word matches many more rows.
    private func addSnippets(_ hits: inout [Hit], length: Int, in tx: SQLiteTransaction) throws(SQLiteError) {
        let name = try index.name.quoted()
        let sql = "SELECT snippet(\(name), -1, ?, ?, '…', ?) FROM \(name) WHERE \(name) MATCH ? AND rowid = ?"
        for position in hits.indices {
            guard let step = plan.steps.first(where: { $0.match == hits[position].match }) else { continue }
            let row = try tx.queryOne(sql, [
                .text(String(SQLiteSearchSnippet.open)), .text(String(SQLiteSearchSnippet.close)),
                .integer(Int64(length)), .text(step.expression), .integer(hits[position].id),
            ])
            hits[position].snippet = try row?.optionalText(0).map(SQLiteSearchSnippet.init(marked:))
        }
    }
}
