// SPDX-License-Identifier: Apache-2.0

public import SQLiteSwift

#if SQLiteChangesets
internal import CSQLiteSwiftChangesets
internal import CSQLiteSwiftIsolated
#endif

extension SQLiteTransaction {
    /// Runs `body` and returns the net changes it made to the named tables.
    ///
    /// ```swift
    /// let (_, changeset) = try await source.write { tx throws(SQLiteError) in
    ///     try tx.capturingChanges(to: ["documents"]) { () throws(SQLiteError) in
    ///         try tx.execute("UPDATE documents SET body = ? WHERE id = ?", [.text(body), .integer(id)])
    ///     }
    /// }
    /// ```
    ///
    /// Writes to other tables, including those of triggers and foreign-key actions, are
    /// made but not captured. Every named table must be an ordinary table with a primary
    /// key that can't be NULL, because SQLite would leave out other rows without an
    /// error. The schema must not change inside `body`.
    ///
    /// The transaction can still roll back after this returns. Hand the changeset on only
    /// after the write has committed. SQLite keeps the old values of every updated and
    /// deleted row in memory until then, so keep one capture small.
    ///
    /// - Parameters:
    ///   - tables: The tables to capture. Derived tables, such as full-text indexes, are
    ///     rebuilt at the target instead.
    ///   - maxBytes: The largest changeset to return, or `nil` for
    ///     `SQLiteLimits.hardMaxResultBytes`.
    ///   - body: The writes to capture.
    /// - Returns: What `body` returned, and its changes.
    /// - Throws: `invalidArgument` for a table that can't be captured, `schemaMismatch` if
    ///   the schema changed, `resultTooLarge` for a changeset over `maxBytes`, `readOnly`
    ///   in a read transaction, `invalidConfiguration` without the `SQLiteChangesets`
    ///   trait, and what `body` threw. Then let the write fail too, or its changes are
    ///   committed without a changeset.
    public func capturingChanges<T>(
        to tables: [SQLiteIdentifier], maxBytes: Int? = nil, _ body: () throws(SQLiteError) -> T
    ) throws(SQLiteError) -> (result: T, changeset: SQLiteChangeset) {
        #if SQLiteChangesets
        guard kind == .write else {
            throw .sqlite(code: .readOnly, message: "a read transaction has no changes to capture")
        }
        let limit = maxBytes ?? limits.hardMaxResultBytes
        guard limit > 0 else { throw .invalidArgument("maxBytes must be positive") }
        guard !tables.isEmpty else { throw .invalidArgument("name at least one table to capture") }
        var described: [SQLiteChangeset.Table] = []
        for identifier in tables {
            guard let table = try changesetTable(identifier.name) else {
                throw .invalidArgument("there is no table \(identifier.name) to capture")
            }
            if !described.contains(table) { described.append(table) }
        }
        let schema = try scalar("PRAGMA main.schema_version")

        var session: UnsafeMutableRawPointer?
        let db = UnsafeMutableRawPointer(try connectionHandle())
        // A DELETE without WHERE that was prepared before a session exists clears the
        // table without telling the session, so nothing prepared earlier may run.
        discardCachedStatements()
        var rc = csqliteswift_session_create(db, &session)
        defer { csqliteswift_session_delete(session) }
        for table in described where rc == SQLITE_OK {
            rc = csqliteswift_session_attach(session, table.name)
        }
        guard rc == SQLITE_OK else { throw engineError(rc) }

        let result = try body()

        let after = try scalar("PRAGMA main.schema_version")
        guard after == schema else {
            throw .schemaMismatch(
                setting: "schema_version during a capture",
                expected: schema.map(String.init(describing:)) ?? "", actual: after.map(String.init(describing:)) ?? "")
        }
        _ = try connectionHandle()
        var size: Int32 = 0
        var buffer: UnsafeMutableRawPointer?
        rc = csqliteswift_session_changeset(session, &size, &buffer)
        defer { csqliteswift_changesets_free(buffer) }
        guard rc == SQLITE_OK else { throw engineError(rc) }
        guard Int(size) <= limit else { throw .resultTooLarge(limit: limit) }
        let bytes = [UInt8](UnsafeRawBufferPointer(start: buffer, count: Int(size)))
        return (result, SQLiteChangeset(bytes: bytes, tables: described))
        #else
        throw .changesetsUnavailable
        #endif
    }

    /// Applies a changeset: all of it, or nothing if this throws.
    ///
    /// First every captured table is compared with this database: name, stored columns
    /// and primary key must be the same, because SQLite would skip a missing table
    /// without an error. Column types, constraints and what the rows mean aren't compared;
    /// compare your own schema version for those.
    ///
    /// A change that doesn't fit its row goes to `onConflict`. Without that closure the
    /// first one aborts. There is no last-write-wins default.
    ///
    /// Foreign-key actions such as `ON DELETE CASCADE` don't run, because the changeset
    /// already carries their effects on captured tables. If the result violates a foreign
    /// key, the changeset is refused. Triggers of this database do run. A trigger that
    /// writes to a captured table repeats changes that the changeset carries and causes
    /// conflicts.
    ///
    /// Live records and projections don't see these writes. Call `requestResync()` on the
    /// model store afterwards.
    ///
    /// - Parameters:
    ///   - changeset: The changes. SQLite checks the format, but not who wrote it: any
    ///     change to a captured table is possible, so accept changesets only from a source
    ///     you trust with those tables.
    ///   - onConflict: Decides about one conflict. It must not use the database.
    /// - Returns: How many conflicts were skipped or replaced.
    /// - Throws: `changesetConflict` after ``SQLiteChangesetResolution/abort`` or a
    ///   foreign-key violation, `schemaMismatch` if a table differs, `corrupt` for bytes
    ///   that aren't a changeset, `readOnly` in a read transaction, `invalidConfiguration`
    ///   without the `SQLiteChangesets` trait, and what `onConflict` threw.
    @discardableResult
    public func apply(
        _ changeset: SQLiteChangeset,
        onConflict: (SQLiteChangesetConflict) throws(SQLiteError) -> SQLiteChangesetResolution = {
            (_) throws(SQLiteError) in .abort
        }
    ) throws(SQLiteError) -> SQLiteChangesetResult {
        #if SQLiteChangesets
        guard kind == .write else {
            throw .sqlite(code: .readOnly, message: "a read transaction can't apply a changeset")
        }
        for table in changeset.tables {
            let actual = try changesetTable(table.name)
            guard actual == table else {
                throw .schemaMismatch(
                    setting: table.name, expected: table.shape, actual: actual?.shape ?? "no such table")
            }
        }
        guard !changeset.isEmpty else { return SQLiteChangesetResult() }
        guard let size = Int32(exactly: changeset.bytes.count) else {
            throw .invalidArgument("a changeset is limited to \(Int32.max) bytes")
        }
        let db = UnsafeMutableRawPointer(try connectionHandle())
        try checkContents(changeset, size)

        // The handler only lives during the call, on this thread.
        return try withoutActuallyEscaping(onConflict) { decide throws(SQLiteError) in
            let handler = ConflictHandler(decide)
            try withSavepoint { () throws(SQLiteError) in
                let rc = changeset.bytes.withUnsafeBytes { bytes in
                    csqliteswift_changeset_apply(
                        db, size, bytes.baseAddress,
                        { context, kind, iterator in
                            guard let context, let iterator else { return CSQLITESWIFT_RESOLVE_ABORT }
                            return Unmanaged<ConflictHandler>.fromOpaque(context).takeUnretainedValue()
                                .resolve(kind, iterator)
                        },
                        Unmanaged.passUnretained(handler).toOpaque())
                }
                if let failure = handler.failure { throw failure }
                guard rc == SQLITE_OK else { throw engineError(rc) }
            }
            return handler.result
        }
        #else
        throw .changesetsUnavailable
        #endif
    }
}

#if SQLiteChangesets
extension SQLiteTransaction {
    /// Reads the whole changeset once: it must be well-formed, and every change must
    /// belong to a table it declares.
    private func checkContents(_ changeset: SQLiteChangeset, _ size: Int32) throws(SQLiteError) {
        let declared = Dictionary(changeset.tables.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let failure: SQLiteError? = changeset.bytes.withUnsafeBytes { bytes in
            var iterator: UnsafeMutableRawPointer?
            var rc = csqliteswift_changeset_start(&iterator, size, bytes.baseAddress)
            guard rc == SQLITE_OK, let iterator else { return Self.malformed(rc) }
            defer { csqliteswift_changeset_finalize(iterator) }
            var count = 0
            while true {
                rc = csqliteswift_changeset_next(iterator)
                guard rc == SQLITE_ROW else { return rc == SQLITE_DONE ? nil : Self.malformed(rc) }
                count += 1
                if count % 1024 == 0 {
                    do throws(SQLiteError) { _ = try connectionHandle() } catch { return error }
                }
                let change = Change(iterator)
                guard let table = declared[change.table] else {
                    return .schemaMismatch(setting: change.table, expected: "a declared table", actual: "undeclared")
                }
                let key = change.isKey.indices.filter { change.isKey[$0] }
                guard change.isKey.count == table.columns.count,
                      key.map({ table.columns[$0] }) == table.primaryKey
                else {
                    return .schemaMismatch(
                        setting: table.name, expected: table.shape,
                        actual: "\(change.isKey.count) columns, primary key at \(key)")
                }
            }
        }
        if let failure { throw failure }
    }

    private static func malformed(_ code: Int32) -> SQLiteError {
        .sqlite(code: SQLiteResultCode(rawValue: code), message: "the bytes aren't a valid changeset")
    }
}

/// The change an iterator points to.
private struct Change {
    let iterator: UnsafeMutableRawPointer
    let table: String
    let operation: SQLiteChangesetConflict.Operation
    let isKey: [Bool]

    init(_ iterator: UnsafeMutableRawPointer) {
        self.iterator = iterator
        var name: UnsafePointer<CChar>?
        var columns: Int32 = 0, code: Int32 = 0, flags: UnsafePointer<UInt8>?
        _ = csqliteswift_changeset_op(iterator, &name, &columns, &code)
        _ = csqliteswift_changeset_pk(iterator, &flags, &columns)
        table = name.map { String(cString: $0) } ?? ""
        operation = switch code {
        case SQLITE_INSERT: .insert
        case SQLITE_DELETE: .delete
        default: .update
        }
        isKey = UnsafeBufferPointer(start: flags, count: flags == nil ? 0 : Int(columns)).map { $0 != 0 }
    }

    typealias Reader = (UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32

    func values(_ read: Reader) -> [SQLiteRawValue?] {
        isKey.indices.map { column in
            var value: UnsafeMutableRawPointer?
            guard read(iterator, Int32(column), &value) == SQLITE_OK, let value else { return nil }
            return Self.decode(OpaquePointer(value))
        }
    }

    private static func decode(_ value: OpaquePointer) -> SQLiteRawValue {
        switch sqlite3_value_type(value) {
        case SQLITE_INTEGER: return .integer(sqlite3_value_int64(value))
        case SQLITE_FLOAT: return .real(sqlite3_value_double(value))
        case SQLITE_TEXT:
            let text = sqlite3_value_text(value)
            return .text([UInt8](UnsafeRawBufferPointer(start: text, count: Int(sqlite3_value_bytes(value)))))
        case SQLITE_BLOB:
            let blob = sqlite3_value_blob(value)
            return .blob([UInt8](UnsafeRawBufferPointer(start: blob, count: Int(sqlite3_value_bytes(value)))))
        default: return .null
        }
    }
}

/// Turns SQLite's conflict callback into typed conflicts and remembers the first failure.
private final class ConflictHandler {
    private let decide: (SQLiteChangesetConflict) throws(SQLiteError) -> SQLiteChangesetResolution
    private(set) var result = SQLiteChangesetResult()
    private(set) var failure: SQLiteError?

    init(_ decide: @escaping (SQLiteChangesetConflict) throws(SQLiteError) -> SQLiteChangesetResolution) {
        self.decide = decide
    }

    func resolve(_ code: Int32, _ iterator: UnsafeMutableRawPointer) -> Int32 {
        // Violations are reported once, at the end. Accepting them would commit a
        // database that breaks its own foreign keys, so this isn't up to the caller.
        guard code != CSQLITESWIFT_CONFLICT_FOREIGN_KEY else {
            var count: Int32 = 0
            _ = csqliteswift_changeset_fk_conflicts(iterator, &count)
            return abort(.changesetConflict("applying the changeset leaves \(count) foreign-key violation(s)"))
        }
        let kind: SQLiteChangesetConflict.Kind = switch code {
        case CSQLITESWIFT_CONFLICT_DATA: .differentValues
        case CSQLITESWIFT_CONFLICT_NOTFOUND: .notFound
        case CSQLITESWIFT_CONFLICT_CONFLICT: .alreadyExists
        default: .constraint
        }
        let change = Change(iterator)
        let old = change.operation == .insert ? nil : change.values(csqliteswift_changeset_old)
        let new = change.operation == .delete ? nil : change.values(csqliteswift_changeset_new)
        let hasRow = kind == .differentValues || kind == .alreadyExists
        let row = old ?? new ?? []
        let conflict = SQLiteChangesetConflict(
            kind: kind, operation: change.operation, table: change.table,
            primaryKey: change.isKey.indices.filter { change.isKey[$0] }.map { row[$0] ?? .null },
            old: old, new: new,
            current: hasRow ? change.values(csqliteswift_changeset_conflict).map { $0 ?? .null } : nil)
        do throws(SQLiteError) {
            switch try decide(conflict) {
            case .abort:
                return abort(.changesetConflict("\(change.operation) in \(change.table): \(kind)"))
            case .skip:
                result.skipped += 1
                return CSQLITESWIFT_RESOLVE_OMIT
            case .replace:
                guard hasRow else {
                    return abort(.misuse("a changeset conflict of kind \(kind) can't be replaced"))
                }
                result.replaced += 1
                return CSQLITESWIFT_RESOLVE_REPLACE
            }
        } catch {
            return abort(error)
        }
    }

    private func abort(_ error: SQLiteError) -> Int32 {
        failure = failure ?? error
        return CSQLITESWIFT_RESOLVE_ABORT
    }
}
#endif

extension SQLiteChangeset.Table {
    var shape: String { "(\(columns.joined(separator: ", "))), primary key (\(primaryKey.joined(separator: ", ")))" }
}

extension SQLiteError {
    static var changesetsUnavailable: SQLiteError {
        .invalidConfiguration(
            "changesets need SQLite's session extension, which this build does not include (enable the SQLiteChangesets trait)")
    }
}
