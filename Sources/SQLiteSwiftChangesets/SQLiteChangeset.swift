// SPDX-License-Identifier: Apache-2.0

public import SQLiteSwift

/// The net row changes of one capture, ready to be applied to another store with the
/// same tables.
///
/// Get one from ``SQLiteSwift/SQLiteTransaction/capturingChanges(to:maxBytes:_:)`` and
/// apply it with ``SQLiteSwift/SQLiteTransaction/apply(_:onConflict:)``. A changeset
/// contains row data, old values included, so protect it like the database itself.
///
/// It is plain data and needs no trait. Encode it with `Codable`, or send ``bytes`` and
/// ``tables`` in a format of your own; applying needs both.
public struct SQLiteChangeset: Sendable, Hashable, Codable {
    /// One captured table, as it was at the source.
    public struct Table: Sendable, Hashable, Codable {
        /// The table's name.
        public var name: String
        /// Its stored columns in order. Generated columns aren't part of a changeset.
        public var columns: [String]
        /// The columns of its primary key, in table order.
        public var primaryKey: [String]

        /// Describes a captured table.
        ///
        /// - Parameters:
        ///   - name: The table's name.
        ///   - columns: Its stored columns in order, without generated ones.
        ///   - primaryKey: The columns of its primary key, in table order.
        public init(name: String, columns: [String], primaryKey: [String]) {
            self.name = name
            self.columns = columns
            self.primaryKey = primaryKey
        }
    }

    /// The changes in SQLite's changeset format.
    public var bytes: [UInt8]
    /// Every captured table, also those without a change.
    public var tables: [Table]

    /// Reassembles a changeset that was stored or sent in parts.
    ///
    /// - Parameters:
    ///   - bytes: The changes in SQLite's changeset format.
    ///   - tables: The captured tables.
    public init(bytes: [UInt8], tables: [Table]) {
        self.bytes = bytes
        self.tables = tables
    }

    /// Whether nothing changed. Changes that cancel each other out leave nothing.
    public var isEmpty: Bool { bytes.isEmpty }
}

/// A change that doesn't fit the row it met, passed to the closure of
/// ``SQLiteSwift/SQLiteTransaction/apply(_:onConflict:)``.
public struct SQLiteChangesetConflict: Sendable, Hashable {
    /// Why a change doesn't fit.
    public enum Kind: Sendable, Hashable {
        /// The row to update or delete holds other values than at the source.
        case differentValues
        /// The row to update or delete doesn't exist.
        case notFound
        /// The row to insert already exists.
        case alreadyExists
        /// The change breaks a `UNIQUE`, `CHECK` or `NOT NULL` constraint.
        case constraint
    }

    /// What the change does.
    public enum Operation: Sendable, Hashable {
        case insert, update, delete
    }

    /// Why the change doesn't fit.
    public let kind: Kind
    /// What the change does.
    public let operation: Operation
    /// The table.
    public let table: String
    /// The row's primary key, in table order.
    public let primaryKey: [SQLiteRawValue]
    /// The source's values before the change, by stored column. `nil` for an insert.
    /// For an update, an element is `nil` where the column didn't change.
    public let old: [SQLiteRawValue?]?
    /// The source's values after the change, by stored column. `nil` for a delete.
    /// For an update, an element is `nil` where the column didn't change.
    public let new: [SQLiteRawValue?]?
    /// The row in this database, by stored column, for ``Kind/differentValues`` and
    /// ``Kind/alreadyExists``.
    public let current: [SQLiteRawValue]?
}

/// What to do with a change that doesn't fit.
public enum SQLiteChangesetResolution: Sendable, Hashable {
    /// Apply nothing of the changeset and throw `SQLiteError.Code.changesetConflict`.
    case abort
    /// Leave the row in this database as it is and continue.
    case skip
    /// Take the source's values. Only for ``SQLiteChangesetConflict/Kind/differentValues``
    /// and ``SQLiteChangesetConflict/Kind/alreadyExists``.
    case replace
}

/// How a changeset was applied.
public struct SQLiteChangesetResult: Sendable, Hashable {
    /// How often the conflict closure answered ``SQLiteChangesetResolution/skip``.
    public var skipped = 0
    /// How often the conflict closure answered ``SQLiteChangesetResolution/replace``.
    public var replaced = 0

    /// Creates a result.
    ///
    /// - Parameters:
    ///   - skipped: The number of skipped changes.
    ///   - replaced: The number of replaced rows.
    public init(skipped: Int = 0, replaced: Int = 0) {
        self.skipped = skipped
        self.replaced = replaced
    }
}

/// What the build offers for changesets.
public enum SQLiteChangesets {
    /// Whether the session extension is compiled in (the `SQLiteChangesets` trait).
    public static var isAvailable: Bool {
        #if SQLiteChangesets
        true
        #else
        false
        #endif
    }
}
