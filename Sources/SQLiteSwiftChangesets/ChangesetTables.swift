// SPDX-License-Identifier: Apache-2.0

internal import SQLiteSwift

extension SQLiteTransaction {
    /// Describes a table, or refuses one whose changes the session extension would
    /// leave out without an error. Returns `nil` if there is no such table.
    func changesetTable(_ name: String) throws(SQLiteError) -> SQLiteChangeset.Table? {
        guard let found = try queryOne(
            "SELECT name, type, wr FROM pragma_table_list WHERE schema = 'main' AND name = ? COLLATE NOCASE", [.text(name)])
        else { return nil }
        let table = try found.text(0), type = try found.text(1), withoutRowID = try found.integer(2) != 0
        guard type == "table", !table.lowercased().hasPrefix("sqlite_") else {
            throw .invalidArgument("changesets can't carry \(table): it isn't an ordinary table")
        }
        // Hidden columns are generated ones; a changeset leaves them out.
        let columns = try query(
            "SELECT name, \"notnull\", pk FROM pragma_table_xinfo(?) WHERE hidden = 0 ORDER BY cid", [.text(table)])
        var names: [String] = [], key: [String] = [], nullable: String?
        for column in columns {
            let name = try column.text(0)
            names.append(name)
            guard try column.integer(2) != 0 else { continue }
            key.append(name)
            if try column.integer(1) == 0 { nullable = name }
        }
        guard !key.isEmpty else {
            throw .invalidArgument("changesets can't carry \(table): it has no primary key")
        }
        if let nullable, !withoutRowID {
            // An INTEGER PRIMARY KEY that is the rowid is never NULL; it has no index of its own.
            let hasIndex = try scalar("SELECT count(*) FROM pragma_index_list(?) WHERE origin = 'pk'", [.text(table)])
            guard hasIndex == .integer(0) else {
                throw .invalidArgument(
                    "changesets can't carry \(table): its key column \(nullable) may be NULL; declare it NOT NULL")
            }
        }
        return SQLiteChangeset.Table(name: table, columns: names, primaryKey: key)
    }
}
