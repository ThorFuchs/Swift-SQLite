// SPDX-License-Identifier: Apache-2.0

public import SQLiteSwift

#if SQLiteVector
internal import CSQLiteSwiftVector
#endif

/// What the build offers for vector search.
public enum SQLiteVectorSearch {
    /// Whether SQLite-Vector is compiled in (the `SQLiteVector` trait).
    public static var isAvailable: Bool {
        #if SQLiteVector
        true
        #else
        false
        #endif
    }

    /// The compiled-in SQLite-Vector version, for example `"1.2.0"`, or `nil` without
    /// the `SQLiteVector` trait.
    public static var extensionVersion: String? {
        #if SQLiteVector
        String(cString: csqliteswift_vector_version())
        #else
        nil
        #endif
    }

    static let extensionName = "SQLiteVector"

    static func register(_ handle: OpaquePointer) -> SQLiteError? {
        #if SQLiteVector
        var message: UnsafeMutablePointer<CChar>?
        let code = csqliteswift_vector_register(UnsafeMutableRawPointer(handle), &message)
        guard code != 0 else { return nil }
        let text = message.map { String(cString: $0) } ?? "registration failed"
        if let message { csqliteswift_vector_free(message) }
        return .sqlite(code: SQLiteResultCode(rawValue: code), message: "SQLite-Vector: \(text)")
        #else
        return .invalidConfiguration(
            "vector columns need SQLite-Vector, which this build does not include (enable the SQLiteVector trait)")
        #endif
    }
}

extension SQLiteConfiguration {
    /// Vector columns to prepare on every connection of the database.
    ///
    /// Empty (the default): SQLite-Vector is not registered at all. Otherwise, at open:
    ///
    /// 1. The writer registers SQLite-Vector, which creates its metadata table
    ///    `_sqliteai_vector` if the file has none.
    /// 2. Migrations run, so vector tables are created by ordinary migrations.
    /// 3. The writer, and then each reader, prepares every declared column with
    ///    `vector_init`. Readers write nothing.
    ///
    /// A column that does not exist after migrations fails the open. Without the
    /// `SQLiteVector` trait a non-empty list fails the open with
    /// `SQLiteError.Code.invalidConfiguration`.
    public var vectorColumns: [SQLiteVectorColumn] {
        get {
            connectionExtensions.first { $0.name == SQLiteVectorSearch.extensionName }?.payload
                as? [SQLiteVectorColumn] ?? []
        }
        set {
            connectionExtensions.removeAll { $0.name == SQLiteVectorSearch.extensionName }
            guard !newValue.isEmpty else { return }
            var statements: [String] = []
            var invalid: SQLiteError?
            for column in newValue {
                do throws(SQLiteError) {
                    statements.append(try column.initializeStatement())
                } catch {
                    invalid = invalid ?? error
                }
            }
            connectionExtensions.append(
                SQLiteConnectionExtension(
                    name: SQLiteVectorSearch.extensionName,
                    payload: newValue,
                    register: { [invalid] handle in invalid ?? SQLiteVectorSearch.register(handle) },
                    initializeSQL: invalid == nil ? statements : []))
        }
    }
}
