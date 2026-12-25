// SPDX-License-Identifier: Apache-2.0

public import SQLiteSwift
public import SQLiteSwiftVector

/// A text column that a search index covers.
///
/// A string literal stands for a column with weight 1: `["title", "body"]`.
public struct SQLiteSearchField: Sendable, Hashable, ExpressibleByStringLiteral {
    /// The column in the source table.
    public var column: SQLiteIdentifier
    /// How much a match in this column counts, relative to the others.
    public var weight: Double

    /// Creates a field.
    ///
    /// - Parameters:
    ///   - column: The column in the source table.
    ///   - weight: How much a match counts, relative to the other fields.
    public init(_ column: SQLiteIdentifier, weight: Double = 1) {
        self.column = column
        self.weight = weight
    }

    /// Creates a field with weight 1.
    public init(stringLiteral value: String) {
        self.init(SQLiteIdentifier(value))
    }
}

/// A search index over text columns of one table.
///
/// Describe the index once, create it in a migration and hand it to a ``SQLiteSearcher``:
///
/// ```swift
/// let articles = SQLiteSearchIndex(
///     "articles_search", table: "articles",
///     fields: [SQLiteSearchField("title", weight: 5), "body"], folding: .german)
///
/// SQLiteMigration(version: 2, name: "search") { tx throws(SQLiteError) in
///     try tx.createSearchIndex(articles)
/// }
/// ```
///
/// The index is an FTS5 table that refers to the source table instead of copying its text.
/// Triggers keep it current in the same transaction as each write. They don't see rows
/// that `INSERT OR REPLACE` removes; use `INSERT … ON CONFLICT DO UPDATE`.
public struct SQLiteSearchIndex: Sendable, Hashable {
    /// The name of the FTS5 table. The word list is `<name>_words` and the triggers are
    /// `<name>_insert`, `<name>_update` and `<name>_delete`.
    public var name: SQLiteIdentifier
    /// The table that holds the text.
    public var table: SQLiteIdentifier
    /// The source table's `INTEGER PRIMARY KEY` column.
    public var rowID: SQLiteIdentifier
    /// The columns to search.
    public var fields: [SQLiteSearchField]
    /// The spellings that count as equal. Changing it needs no new index.
    public var folding: SQLiteSearchFolding
    /// The column with embeddings of the rows, for searching by meaning. It must also be
    /// listed in `SQLiteConfiguration.vectorColumns`.
    public var vectorColumn: SQLiteVectorColumn?

    /// Describes an index.
    ///
    /// - Parameters:
    ///   - name: The name of the FTS5 table.
    ///   - table: The table that holds the text.
    ///   - rowID: The source table's `INTEGER PRIMARY KEY` column.
    ///   - fields: The columns to search.
    ///   - folding: The spellings that count as equal.
    ///   - vectorColumn: The column with embeddings of the rows, if there is one.
    public init(
        _ name: SQLiteIdentifier, table: SQLiteIdentifier, rowID: SQLiteIdentifier = "id",
        fields: [SQLiteSearchField], folding: SQLiteSearchFolding = .standard,
        vectorColumn: SQLiteVectorColumn? = nil
    ) {
        self.name = name
        self.table = table
        self.rowID = rowID
        self.fields = fields
        self.folding = folding
        self.vectorColumn = vectorColumn
    }

    var words: SQLiteIdentifier { SQLiteIdentifier(name.name + "_words") }

    func trigger(_ event: String) throws(SQLiteError) -> String {
        try SQLiteIdentifier("\(name.name)_\(event)").quoted()
    }

    func validate() throws(SQLiteError) {
        guard !fields.isEmpty else { throw .invalidConfiguration("search index \(name): no fields") }
        for field in fields where !field.weight.isFinite || field.weight < 0 {
            throw .invalidConfiguration("search index \(name): the weight of \(field.column) must be 0 or more")
        }
        if let vectorColumn, vectorColumn.table != table.name {
            throw .invalidConfiguration(
                "search index \(name): the vector column belongs to \(vectorColumn.table), not \(table)")
        }
    }
}

extension SQLiteTransaction {
    /// Creates a search index and fills it from the rows that exist. Run it in a migration.
    ///
    /// - Throws: `SQLiteError.Code.schemaMismatch` when the source table's row ID column is
    ///   not its `INTEGER PRIMARY KEY`. Other row IDs can change in a `VACUUM`.
    public func createSearchIndex(_ index: SQLiteSearchIndex) throws(SQLiteError) {
        try index.validate()
        let key = try query(
            "SELECT 1 FROM pragma_table_info(?1) WHERE name = ?2 COLLATE NOCASE AND pk = 1 AND upper(type) = 'INTEGER' AND (SELECT count(*) FROM pragma_table_info(?1) WHERE pk > 0) = 1",
            [.text(index.table.name), .text(index.rowID.name)])
        guard !key.isEmpty else {
            throw .schemaMismatch(
                setting: "\(index.table).\(index.rowID)", expected: "INTEGER PRIMARY KEY", actual: "another column")
        }
        let name = try index.name.quoted()
        let table = try index.table.quoted()
        let rowID = try index.rowID.quoted()
        var columns: [String] = []
        for field in index.fields { columns.append(try field.column.quoted()) }
        let list = columns.joined(separator: ", ")
        func values(_ row: String) -> String { ([rowID] + columns).map { "\(row).\($0)" }.joined(separator: ", ") }
        // The delete command needs the old text, because the index doesn't store it.
        let remove = "INSERT INTO \(name) (\(name), rowid, \(list)) VALUES ('delete', \(values("old")));"
        let add = "INSERT INTO \(name) (rowid, \(list)) VALUES (\(values("new")));"
        // Diacritics stay in the index, so that suggestions show words as they are written.
        try execute("""
            CREATE VIRTUAL TABLE \(name) USING fts5(\(list), content=\(table), content_rowid=\(rowID),
                tokenize='unicode61 remove_diacritics 0', prefix='2 3')
            """)
        try execute("CREATE VIRTUAL TABLE \(try index.words.quoted()) USING fts5vocab(\(name), 'row')")
        try execute("CREATE TRIGGER \(try index.trigger("insert")) AFTER INSERT ON \(table) BEGIN \(add) END")
        try execute("CREATE TRIGGER \(try index.trigger("delete")) AFTER DELETE ON \(table) BEGIN \(remove) END")
        try execute("""
            CREATE TRIGGER \(try index.trigger("update")) AFTER UPDATE OF \(rowID), \(list) ON \(table)
            BEGIN \(remove) \(add) END
            """)
        try rebuildSearchIndex(index)
    }

    /// Fills a search index again from its source table, for example after rows changed
    /// while the triggers were missing.
    public func rebuildSearchIndex(_ index: SQLiteSearchIndex) throws(SQLiteError) {
        let name = try index.name.quoted()
        try execute("INSERT INTO \(name) (\(name)) VALUES ('rebuild')")
    }

    /// Removes a search index and its triggers. The source table stays as it is.
    public func dropSearchIndex(_ index: SQLiteSearchIndex) throws(SQLiteError) {
        for event in ["insert", "update", "delete"] { try execute("DROP TRIGGER IF EXISTS \(try index.trigger(event))") }
        try execute("DROP TABLE IF EXISTS \(try index.words.quoted())")
        try execute("DROP TABLE IF EXISTS \(try index.name.quoted())")
    }
}
