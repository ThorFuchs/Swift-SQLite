// SPDX-License-Identifier: Apache-2.0

/// A default-deny policy for what SQL may do on a connection.
///
/// A confined connection is opened read-only and configured with
/// `SQLITE_DBCONFIG_DEFENSIVE`, `trusted_schema=OFF`, `query_only=ON`,
/// `temp_store=MEMORY`, no attached databases and the finite ``EngineLimits``. Every
/// setting is read back after it is applied; a mismatch fails the open with
/// ``SQLiteError/Code/settingMismatch``.
///
/// An authorizer stays installed for the connection's lifetime, so it also checks
/// every statement SQLite prepares again after a schema change. It permits only:
/// - `SELECT`, including recursive common table expressions;
/// - reading the tables ``tables`` declares (a declared view also grants the reads
///   it makes on its own tables);
/// - calling the functions ``functions`` declares. A table-valued function such as
///   `json_each` is declared as a function. A declared function never grants a
///   table: a table or view named like a function (`length`, or one that shadows
///   `json_each`) needs ``tables``.
///
/// Table and function names compare as SQLite compares identifiers: ASCII letters
/// ignore case, every other UTF-8 byte must match. Canonically equivalent Unicode
/// spellings with different bytes are different names, though Swift's `String`
/// treats them as equal.
///
/// Everything else is refused with ``SQLiteError/Code/notAuthorized``, naming the
/// refused action: writes, schema changes, `ATTACH` and `DETACH`, `PRAGMA`,
/// transaction control, `load_extension`, and undeclared tables, virtual tables and
/// functions.
///
/// Confinement limits what SQL can do through this connection. It is not a sandbox:
/// it doesn't protect against another process with access to the file, and it
/// doesn't make a corrupt or malicious file safe to open with other tools.
public struct SQLiteConfinement: Sendable, Hashable {
    /// The tables a confined connection may read.
    public struct TableAuthority: Sendable, Hashable {
        enum Storage: Sendable, Hashable {
            case allInMain
            case only(Set<SQLiteIdentifierKey>)
        }
        let storage: Storage

        /// Every table and view of the `main` schema, including `sqlite_schema`.
        /// Eponymous virtual tables (`pragma_*`, `dbstat`, `sqlite_dbpage`, …) are
        /// not tables of the schema and stay refused unless declared as functions.
        public static let allInMain = TableAuthority(storage: .allInMain)

        /// Only the named tables and views of the `main` schema. Names compare as
        /// SQLite compares identifiers: ASCII letters ignore case, every other byte of
        /// the UTF-8 name must match exactly. Unicode-equivalent spellings with
        /// different bytes are different tables.
        ///
        /// A `Set<String>` treats canonically equivalent strings as one element, so
        /// it can hold only one of two such spellings; that is the one permitted.
        public static func only(_ names: Set<String>) -> TableAuthority {
            TableAuthority(storage: .only(Set(names.map(SQLiteIdentifierKey.init))))
        }

        func permits(_ table: SQLiteIdentifierKey) -> Bool {
            switch storage {
            case .allInMain:
                return !table.hasPrefix(pragmaPrefix) && !tableValuedFunctions.contains(table)
                    && !otherEponymousTables.contains(table)
            case .only(let names):
                return names.contains(table)
            }
        }
    }

    /// Finite values for SQLite's run-time limits (`sqlite3_limit`) on a confined
    /// connection. Each must be positive. SQLite may cap a value at its compile-time
    /// maximum; a lower effective value is accepted, a higher one is refused.
    /// Attached databases are always limited to zero.
    public struct EngineLimits: Sendable, Hashable {
        /// The longest SQL text, in bytes. Default 100,000.
        public var sqlLength: Int
        /// The most columns in a table, result or index. Default 500.
        public var columns: Int
        /// The deepest expression tree. Default 100.
        public var expressionDepth: Int
        /// The most terms in a compound `SELECT`. Default 50.
        public var compoundSelect: Int
        /// The most arguments to a function. Default 32.
        public var functionArguments: Int
        /// The longest `LIKE` or `GLOB` pattern, in bytes. Default 1,000.
        public var likePatternLength: Int
        /// The highest parameter number. Default 1,000.
        public var variables: Int

        /// Limits with the given values; the defaults suit acquisition queries.
        public init(
            sqlLength: Int = 100_000, columns: Int = 500, expressionDepth: Int = 100,
            compoundSelect: Int = 50, functionArguments: Int = 32,
            likePatternLength: Int = 1_000, variables: Int = 1_000
        ) {
            self.sqlLength = sqlLength
            self.columns = columns
            self.expressionDepth = expressionDepth
            self.compoundSelect = compoundSelect
            self.functionArguments = functionArguments
            self.likePatternLength = likePatternLength
            self.variables = variables
        }

        /// The limits as (name, SQLite limit id, value), in a fixed order.
        var entries: [(name: String, id: Int32, value: Int)] {
            [
                ("sqlLength", 1, sqlLength),            // SQLITE_LIMIT_SQL_LENGTH
                ("columns", 2, columns),                // SQLITE_LIMIT_COLUMN
                ("expressionDepth", 3, expressionDepth), // SQLITE_LIMIT_EXPR_DEPTH
                ("compoundSelect", 4, compoundSelect),  // SQLITE_LIMIT_COMPOUND_SELECT
                ("functionArguments", 6, functionArguments), // SQLITE_LIMIT_FUNCTION_ARG
                ("attached", 7, 0),                     // SQLITE_LIMIT_ATTACHED
                ("likePatternLength", 8, likePatternLength), // SQLITE_LIMIT_LIKE_PATTERN_LENGTH
                ("variables", 9, variables),            // SQLITE_LIMIT_VARIABLE_NUMBER
            ]
        }

        func validate() throws(SQLiteError) {
            for entry in entries where entry.name != "attached" {
                guard entry.value > 0, entry.value <= Int(Int32.max) else {
                    throw .invalidConfiguration("engineLimits.\(entry.name) must be in 1...\(Int32.max)")
                }
            }
        }
    }

    /// The tables statements may read. Default ``TableAuthority/allInMain``.
    public var tables: TableAuthority
    /// The SQL functions statements may call. Names compare by their UTF-8 bytes,
    /// with ASCII letters ignoring case. Default ``defaultFunctions``.
    public var functions: Set<String>
    /// SQLite's run-time limits on the connection.
    public var engineLimits: EngineLimits

    /// A policy with the given tables, functions and limits.
    public init(
        tables: TableAuthority = .allInMain,
        functions: Set<String> = SQLiteConfinement.defaultFunctions,
        engineLimits: EngineLimits = EngineLimits()
    ) {
        self.tables = tables
        self.functions = functions
        self.engineLimits = engineLimits
    }

    /// Read every table of `main` with the ``defaultFunctions``.
    public static let readOnly = SQLiteConfinement()

    /// SQLite's built-in core, aggregate, window, date and time, math and JSON
    /// functions, including the `->` and `->>` operators and the table-valued
    /// `json_each` and `json_tree`.
    ///
    /// Left out: `load_extension`, `random` and `randomblob`, functions that
    /// describe the engine or the connection (`sqlite_version`,
    /// `sqlite_compileoption_used`, `changes`, `last_insert_rowid`, …) and
    /// extension functions such as FTS5's `bm25`. Add the ones a query needs.
    public static let defaultFunctions: Set<String> = [
        // Core scalar functions.
        "abs", "char", "coalesce", "concat", "concat_ws", "format", "glob", "hex", "if",
        "ifnull", "iif", "instr", "length", "like", "likelihood", "likely", "lower",
        "ltrim", "max", "min", "nullif", "octet_length", "printf", "quote", "replace",
        "round", "rtrim", "sign", "soundex", "substr", "substring", "trim", "typeof",
        "unhex", "unicode", "unlikely", "upper", "zeroblob",
        // Aggregates.
        "avg", "count", "group_concat", "string_agg", "sum", "total",
        // Window functions.
        "cume_dist", "dense_rank", "first_value", "lag", "last_value", "lead",
        "nth_value", "ntile", "percent_rank", "rank", "row_number",
        // Date and time.
        "date", "datetime", "julianday", "strftime", "time", "timediff", "unixepoch",
        // Math (present when SQLite was built with them).
        "acos", "acosh", "asin", "asinh", "atan", "atan2", "atanh", "ceil", "ceiling",
        "cos", "cosh", "degrees", "exp", "floor", "ln", "log", "log10", "log2", "mod",
        "pi", "pow", "power", "radians", "sin", "sinh", "sqrt", "tan", "tanh", "trunc",
        // JSON. The modifying functions return a new value; they never write.
        "->", "->>", "json", "jsonb", "json_array", "jsonb_array", "json_array_length",
        "json_error_position", "json_extract", "jsonb_extract", "json_insert",
        "jsonb_insert", "json_object", "jsonb_object", "json_patch", "jsonb_patch",
        "json_pretty", "json_quote", "json_remove", "jsonb_remove", "json_replace",
        "jsonb_replace", "json_set", "jsonb_set", "json_type", "json_valid",
        "json_group_array", "jsonb_group_array", "json_group_object",
        "jsonb_group_object", "json_each", "json_tree", "jsonb_each", "jsonb_tree",
    ]

    func validate() throws(SQLiteError) {
        try engineLimits.validate()
        let loadExtension = SQLiteIdentifierKey("load_extension")
        for function in functions where SQLiteIdentifierKey(function) == loadExtension {
            throw .invalidConfiguration("load_extension can't be permitted on a confined connection")
        }
    }

    /// The policy in the form the authorizer checks: identifiers as byte keys.
    struct Authority: Sendable {
        let tables: TableAuthority
        let functions: Set<SQLiteIdentifierKey>
        /// The declared functions that are table-valued (`json_each`, …): their
        /// reads appear as reads of a table with the function's name.
        let declaredTableFunctions: Set<SQLiteIdentifierKey>

        init(_ confinement: SQLiteConfinement) {
            tables = confinement.tables
            functions = Set(confinement.functions.map(SQLiteIdentifierKey.init))
            declaredTableFunctions = functions.intersection(tableValuedFunctions)
        }

        func permitsFunction(_ name: SQLiteIdentifierKey) -> Bool {
            functions.contains(name)
        }

        /// Whether the authorizer permits an action. The arguments are SQLite's four
        /// authorizer strings: two action-specific ones, the database name and the
        /// innermost view or trigger. `shadowed` holds the table-valued function
        /// names that a table or view of the schema has taken over.
        func permits(
            action: Int32, _ first: SQLiteIdentifierKey?, _ second: SQLiteIdentifierKey?,
            database: SQLiteIdentifierKey?, accessor: SQLiteIdentifierKey?,
            shadowed: Set<SQLiteIdentifierKey>
        ) -> Bool {
            switch action {
            case 21, 33:  // SQLITE_SELECT, SQLITE_RECURSIVE
                return true
            case 20:  // SQLITE_READ: table, column
                guard database == nil || database == mainSchema, let table = first else { return false }
                if tables.permits(table) { return true }
                // A declared table-valued function is read like a table of its name;
                // a declared scalar function never grants a table. A schema object
                // with that name shadows the function and needs table authority.
                if declaredTableFunctions.contains(table), !shadowed.contains(table) { return true }
                // A declared view grants the reads it makes on its own tables.
                if let accessor, tables.permits(accessor) { return true }
                return false
            case 31:  // SQLITE_FUNCTION: (nil, name)
                guard let name = second else { return false }
                return permitsFunction(name)
            default:
                return false
            }
        }
    }
}

/// An SQL identifier as SQLite compares it: the exact UTF-8 bytes, with ASCII
/// letters folded to lower case. Unlike `String` equality, canonically equivalent
/// but byte-distinct spellings stay distinct.
struct SQLiteIdentifierKey: Hashable, Sendable {
    let bytes: [UInt8]

    init(_ string: String) {
        bytes = string.utf8.map(foldASCII)
    }

    init(cString: UnsafePointer<CChar>) {
        var folded: [UInt8] = []
        var pointer = UnsafeRawPointer(cString).assumingMemoryBound(to: UInt8.self)
        while pointer.pointee != 0 {
            folded.append(foldASCII(pointer.pointee))
            pointer += 1
        }
        bytes = folded
    }

    func hasPrefix(_ prefix: SQLiteIdentifierKey) -> Bool {
        bytes.starts(with: prefix.bytes)
    }
}

private func foldASCII(_ byte: UInt8) -> UInt8 {
    (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
}

private let mainSchema = SQLiteIdentifierKey("main")
private let pragmaPrefix = SQLiteIdentifierKey("pragma_")
/// The schema-table prefix SQLiteSwift's error messages recognize.
let sqliteTablePrefix = SQLiteIdentifierKey("sqlite_")

/// Table-valued functions whose reads the authorizer sees as table reads.
let tableValuedFunctions: Set<SQLiteIdentifierKey> = Set([
    "json_each", "json_tree", "jsonb_each", "jsonb_tree", "generate_series", "carray",
].map(SQLiteIdentifierKey.init))

/// Other eponymous virtual tables that ``SQLiteConfinement/TableAuthority/allInMain``
/// doesn't count as tables of the schema.
private let otherEponymousTables: Set<SQLiteIdentifierKey> = Set([
    "dbstat", "sqlite_dbpage", "sqlite_stmt", "sqlite_dbdata", "sqlite_dbptr",
    "fts3tokenize", "fts5vocab", "zipfile", "fsdir", "completion",
].map(SQLiteIdentifierKey.init))

/// A readable name for an authorizer action code, for error messages.
func authorizerActionName(_ action: Int32) -> String {
    switch action {
    case 1: "CREATE INDEX"
    case 2: "CREATE TABLE"
    case 3: "CREATE TEMP INDEX"
    case 4: "CREATE TEMP TABLE"
    case 5: "CREATE TEMP TRIGGER"
    case 6: "CREATE TEMP VIEW"
    case 7: "CREATE TRIGGER"
    case 8: "CREATE VIEW"
    case 9: "DELETE"
    case 10: "DROP INDEX"
    case 11: "DROP TABLE"
    case 12: "DROP TEMP INDEX"
    case 13: "DROP TEMP TABLE"
    case 14: "DROP TEMP TRIGGER"
    case 15: "DROP TEMP VIEW"
    case 16: "DROP TRIGGER"
    case 17: "DROP VIEW"
    case 18: "INSERT"
    case 19: "PRAGMA"
    case 20: "READ"
    case 21: "SELECT"
    case 22: "transaction control"
    case 23: "UPDATE"
    case 24: "ATTACH"
    case 25: "DETACH"
    case 26: "ALTER TABLE"
    case 27: "REINDEX"
    case 28: "ANALYZE"
    case 29: "CREATE VIRTUAL TABLE"
    case 30: "DROP VIRTUAL TABLE"
    case 31: "function call"
    case 32: "SAVEPOINT"
    case 33: "RECURSIVE"
    default: "action \(action)"
    }
}
