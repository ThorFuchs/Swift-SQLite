// SPDX-License-Identifier: Apache-2.0

/// An engine extension that a product of this package registers on each connection
/// of a database, without exposing the connection handle publicly.
///
/// - `register` runs right after a connection is configured, as SQLiteSwift's own
///   work: the authorizer does not apply, so an extension may create its metadata.
///   The writer registers first, before migrations, so readers find what it created.
/// - `initializeSQL` runs after migrations on the writer and after registration on
///   each reader, also as SQLiteSwift's own statements; it must not write.
///
/// Sources (``SQLiteSource``) never register extensions.
package struct SQLiteConnectionExtension: Sendable {
    /// Registers the extension on the raw `sqlite3*` handle. Returns the error that
    /// fails the open, or `nil`.
    package typealias Register = @Sendable (_ handle: OpaquePointer) -> SQLiteError?

    /// A stable name, used to find the extension again in a configuration.
    package var name: String
    package var register: Register
    package var initializeSQL: [String]
    /// What the owning product needs to describe its own configuration.
    package var payload: any Sendable

    package init(name: String, payload: any Sendable, register: @escaping Register, initializeSQL: [String]) {
        self.name = name
        self.payload = payload
        self.register = register
        self.initializeSQL = initializeSQL
    }
}

extension SQLiteConnectionCore {
    /// Registers the configured extensions on this connection.
    func registerExtensions() throws(SQLiteError) {
        guard !configuration.connectionExtensions.isEmpty else { return }
        let db = try handle()
        internalStatement = true
        defer { internalStatement = false }
        for connectionExtension in configuration.connectionExtensions {
            if let error = connectionExtension.register(db) { throw error }
        }
    }

    /// Runs the extensions' per-connection initialization SQL.
    func initializeExtensions() throws(SQLiteError) {
        for connectionExtension in configuration.connectionExtensions {
            for sql in connectionExtension.initializeSQL {
                try execInternal(sql)
            }
        }
    }
}
