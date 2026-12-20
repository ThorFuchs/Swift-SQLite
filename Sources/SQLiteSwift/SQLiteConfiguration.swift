// SPDX-License-Identifier: Apache-2.0

/// The `synchronous` setting for every connection.
///
/// `OFF` is deliberately not offered: it gives up durability. The cases are complete.
public enum SQLiteSynchronous: String, Sendable, Hashable {
    /// `PRAGMA synchronous=FULL`, the default. In WAL mode, every commit syncs the WAL,
    /// so a committed transaction survives power loss.
    case full
    /// `PRAGMA synchronous=NORMAL`, an explicit opt-in. In WAL mode, the most recent
    /// commits can roll back after power loss or an OS crash (not after a process crash).
    case normal
    /// `PRAGMA synchronous=EXTRA`. Like `FULL`; in rollback-journal mode it also syncs
    /// the directory after the journal is deleted. In WAL mode it behaves like `FULL`.
    case extra

    var pragmaValue: String {
        switch self {
        case .full: "FULL"
        case .normal: "NORMAL"
        case .extra: "EXTRA"
        }
    }

    /// The value `PRAGMA synchronous` reads back.
    var level: Int {
        switch self {
        case .normal: 1
        case .full: 2
        case .extra: 3
        }
    }
}

/// How a file database journals its writes.
///
/// A struct rather than an enum, so modes can be added in minor releases.
public struct SQLiteJournalMode: Sendable, Hashable, CustomStringConvertible {
    let pragmaValue: String

    /// `PRAGMA journal_mode=WAL`, the default: readers and the writer don't block each
    /// other; the `-wal` and `-shm` files live next to the database.
    public static let wal = SQLiteJournalMode(pragmaValue: "wal")

    /// `PRAGMA journal_mode=DELETE`: a rollback journal that exists only during a
    /// write and is deleted at commit. No sidecar files between writes, and the file
    /// stays self-contained. Requires `readerCount == 0`.
    public static let delete = SQLiteJournalMode(pragmaValue: "delete")

    public var description: String { pragmaValue }
}

/// The iOS data-protection class for the database, WAL and shared-memory files.
///
/// It is passed to SQLite's `SQLITE_OPEN_FILEPROTECTION_*` open flags. It applies on
/// iOS only and is ignored on macOS and Linux. These are Apple's four protection
/// classes; the cases are complete.
public enum SQLiteFileProtection: String, Sendable, Hashable {
    /// Readable only while the device is unlocked.
    case complete
    /// Files that are already open stay usable after the device locks.
    case completeUnlessOpen
    /// Readable after the user unlocks the device once after boot.
    case completeUntilFirstUserAuthentication
    /// No data protection.
    case none

    /// The `SQLITE_OPEN_FILEPROTECTION_*` flag value (from Apple's `sqlite3.h`).
    var openFlag: Int32 {
        switch self {
        case .complete: 0x0010_0000
        case .completeUnlessOpen: 0x0020_0000
        case .completeUntilFirstUserAuthentication: 0x0030_0000
        case .none: 0x0040_0000
        }
    }
}

/// Size and count limits. All values come from configuration; nothing is unbounded.
public struct SQLiteLimits: Sendable, Hashable {
    /// The byte budget of one query result when the query doesn't set its own.
    /// Default: 1 MiB.
    public var defaultMaxResultBytes: Int
    /// The hard cap for any per-query byte budget, BLOB read, bound value and row.
    ///
    /// It is also applied as `SQLITE_LIMIT_LENGTH`, so SQLite itself refuses strings,
    /// BLOBs and rows larger than this with ``SQLiteError/Code/tooBig``. Default: 16 MiB.
    public var hardMaxResultBytes: Int
    /// The row limit of one query when the query doesn't set its own. Default: 10,000.
    public var defaultMaxRows: Int
    /// The number of prepared statements each connection keeps cached (least recently
    /// used are finalized first). `0` disables the cache. Default: 32.
    public var statementCacheCapacity: Int

    /// Creates limits; every argument has a finite default.
    ///
    /// - Parameters:
    ///   - defaultMaxResultBytes: The byte budget of a query that sets none.
    ///   - hardMaxResultBytes: The cap for any byte budget, BLOB, bound value and row.
    ///   - defaultMaxRows: The row limit of a query that sets none.
    ///   - statementCacheCapacity: Prepared statements cached per connection; `0`
    ///     disables the cache.
    public init(
        defaultMaxResultBytes: Int = 1 << 20,
        hardMaxResultBytes: Int = 16 << 20,
        defaultMaxRows: Int = 10_000,
        statementCacheCapacity: Int = 32
    ) {
        self.defaultMaxResultBytes = defaultMaxResultBytes
        self.hardMaxResultBytes = hardMaxResultBytes
        self.defaultMaxRows = defaultMaxRows
        self.statementCacheCapacity = statementCacheCapacity
    }

    func validate() throws(SQLiteError) {
        guard hardMaxResultBytes > 0, hardMaxResultBytes <= 1_000_000_000 else {
            throw .invalidConfiguration("hardMaxResultBytes must be in 1...1_000_000_000")
        }
        guard defaultMaxResultBytes > 0, defaultMaxResultBytes <= hardMaxResultBytes else {
            throw .invalidConfiguration("defaultMaxResultBytes must be in 1...hardMaxResultBytes")
        }
        guard defaultMaxRows > 0 else {
            throw .invalidConfiguration("defaultMaxRows must be positive")
        }
        guard (0...1024).contains(statementCacheCapacity) else {
            throw .invalidConfiguration("statementCacheCapacity must be in 0...1024")
        }
    }
}

/// Per-query limits. `nil` fields use the configured defaults from ``SQLiteLimits``.
public struct SQLiteQueryLimits: Sendable, Hashable {
    /// The maximum number of rows. More rows throw ``SQLiteError/Code/rowLimitExceeded``.
    public var maxRows: Int?
    /// The maximum total bytes of all values. More throw ``SQLiteError/Code/resultTooLarge``.
    /// Must not exceed ``SQLiteLimits/hardMaxResultBytes``.
    public var maxBytes: Int?

    /// Creates per-query limits.
    ///
    /// - Parameters:
    ///   - maxRows: The row limit, or `nil` for ``SQLiteLimits/defaultMaxRows``.
    ///   - maxBytes: The byte budget, or `nil` for ``SQLiteLimits/defaultMaxResultBytes``.
    public init(maxRows: Int? = nil, maxBytes: Int? = nil) {
        self.maxRows = maxRows
        self.maxBytes = maxBytes
    }
}

/// Bounds on the time and work of one operation (one `read`, `write` or
/// `writeOrRollback` call). `nil` fields are unbounded.
///
/// When a bound is reached, SQLiteSwift stops the running statement, rolls the
/// transaction back and throws ``SQLiteError/Code/deadlineExceeded`` or
/// ``SQLiteError/Code/instructionLimitExceeded``. The first cause wins: an operation
/// that was cancelled first still throws ``SQLiteError/Code/interrupted``.
public struct SQLiteOperationLimits: Sendable, Hashable {
    /// The wall-clock budget, measured on `ContinuousClock` from the moment the call
    /// starts, including the wait for a free connection and for locks. A deadline that
    /// passes after `COMMIT` was issued no longer stops the commit.
    public var timeout: Duration?
    /// The budget of SQLite virtual-machine instructions across all statements of the
    /// operation. SQLiteSwift counts in steps of
    /// ``SQLiteOperationLimits/instructionCheckInterval`` instructions, so an operation
    /// stops within that many instructions after crossing the budget.
    public var maxInstructions: Int?

    /// How often (in virtual-machine instructions) SQLiteSwift checks the limits and
    /// cancellation while a statement runs.
    public static let instructionCheckInterval = 1000

    /// No time or instruction bound.
    public static let unlimited = SQLiteOperationLimits()

    /// Creates operation limits.
    ///
    /// - Parameters:
    ///   - timeout: The wall-clock budget in (0, 86400] seconds, or `nil` for none.
    ///   - maxInstructions: The positive instruction budget, or `nil` for none.
    public init(timeout: Duration? = nil, maxInstructions: Int? = nil) {
        self.timeout = timeout
        self.maxInstructions = maxInstructions
    }

    func validate() throws(SQLiteError) {
        if let timeout, timeout <= .zero || timeout > .seconds(86_400) {
            throw .invalidArgument("timeout must be in (0, 86400] seconds")
        }
        if let maxInstructions, maxInstructions <= 0 {
            throw .invalidArgument("maxInstructions must be positive")
        }
    }
}

/// How to open a database.
///
/// The default is a file database in WAL mode with one writer connection and four
/// reader connections, `synchronous=FULL` and a 5-second busy timeout. For a private
/// single-writer store in rollback mode, use ``rollbackStore(path:)``.
public struct SQLiteConfiguration: Sendable {
    /// Where the database lives.
    public enum Storage: Sendable, Hashable {
        /// A database file at this path. It is created if it doesn't exist.
        case file(path: String)
        /// A private in-memory database. Requires `readerCount == 0`.
        case inMemory
    }

    /// Where the database lives: a file path or a private in-memory database.
    public var storage: Storage
    /// The number of read-only reader connections (default 4). `0` selects a single
    /// connection: reads then run on the writer connection, one at a time.
    public var readerCount: Int
    /// The `synchronous` setting. Default ``SQLiteSynchronous/full``.
    public var synchronous: SQLiteSynchronous
    /// The journal mode of a file database, applied at open and read back; a mismatch
    /// throws ``SQLiteError/Code/settingMismatch`` and never falls back to another
    /// mode. Default ``SQLiteJournalMode/wal``. Ignored for in-memory databases.
    public var journalMode: SQLiteJournalMode
    /// How long a statement waits for a lock before failing with ``SQLiteError/Code/busy``.
    /// Default 5 seconds; at most 10 minutes.
    public var busyTimeout: Duration
    /// Size and count limits.
    public var limits: SQLiteLimits
    /// `PRAGMA foreign_keys`. Default `true`.
    public var foreignKeys: Bool
    /// `PRAGMA wal_autocheckpoint` in pages. `0` turns automatic checkpoints off. Default 1000.
    public var walAutoCheckpointPages: Int
    /// `PRAGMA fullfsync` and `PRAGMA checkpoint_fullfsync` on Apple platforms: sync
    /// with `F_FULLFSYNC`, which also flushes the drive's write cache, so a returned
    /// write survives power loss. Default `true` on Apple platforms (opt out with
    /// `false` for speed); ignored on Linux. Both settings are read back after opening.
    public var appleFullFSync: Bool
    /// The iOS data-protection class for new files. Ignored outside iOS. Default `nil`
    /// (the app's default class).
    public var fileProtection: SQLiteFileProtection?
    /// The clock used by expiry helpers. Default ``SQLiteSystemClock``.
    public var clock: any SQLiteClock
    /// The limits of every `read`, `write` and `writeOrRollback` call that doesn't
    /// pass its own. Default ``SQLiteOperationLimits/unlimited``.
    public var operationLimits: SQLiteOperationLimits
    /// The file's identity (`application_id`, and optionally `page_size` and
    /// `auto_vacuum`), written to new files and checked on existing ones. Default
    /// `nil` (no check).
    public var fileIdentity: SQLiteFileIdentity?
    /// Watches every operation, for metrics, tracing and logs (see
    /// ``SQLiteObserver``). Default `nil`.
    public var observer: (any SQLiteObserver)?
    /// Records a checksum of every applied migration in the table
    /// `sqliteswift_migration_checksums` and, on every open, refuses a file whose
    /// applied migrations have changed since (``SQLiteError/Code/migrationModified``),
    /// before any new migration runs. Migrations without a recorded checksum (an
    /// existing file, or this option turned on later) are recorded, not refused.
    /// Default `false`.
    public var verifiesMigrationChecksums: Bool
    /// Turns off double-quoted string literals on every connection
    /// (`SQLITE_DBCONFIG_DQS_DML` and `SQLITE_DBCONFIG_DQS_DDL` set to 0, each read
    /// back at open). `"name"` then always names a column or table, and a misspelled
    /// identifier fails with "no such column" instead of becoming a string. Write
    /// string literals with single quotes.
    ///
    /// The vendored engine on Linux is compiled with `SQLITE_DQS=0`, so the option
    /// changes nothing there. Apple's system SQLite accepts double-quoted strings
    /// unless this is on. Existing schemas that use them in `CHECK`, `DEFAULT` or
    /// index expressions may fail to load. Default `false` (the engine's own setting).
    public var rejectsDoubleQuotedStrings: Bool

    /// Engine extensions registered on every connection of a database (package-internal;
    /// products of this package, such as SQLiteSwiftVector, set it). Empty by default.
    package var connectionExtensions: [SQLiteConnectionExtension] = []

    /// A file database with the defaults described on ``SQLiteConfiguration``.
    public init(path: String) {
        self.storage = .file(path: path)
        self.readerCount = 4
        self.synchronous = .full
        self.journalMode = .wal
        self.busyTimeout = .seconds(5)
        self.limits = SQLiteLimits()
        self.foreignKeys = true
        self.walAutoCheckpointPages = 1000
        self.appleFullFSync = true
        self.fileProtection = nil
        self.clock = SQLiteSystemClock()
        self.operationLimits = .unlimited
        self.fileIdentity = nil
        self.observer = nil
        self.verifiesMigrationChecksums = false
        self.rejectsDoubleQuotedStrings = false
    }

    /// The file path, or `":memory:"`.
    var path: String {
        switch storage {
        case .file(let path): path
        case .inMemory: ":memory:"
        }
    }

    /// A file database that uses one connection for reads and writes.
    public static func singleConnection(path: String) -> SQLiteConfiguration {
        var configuration = SQLiteConfiguration(path: path)
        configuration.readerCount = 0
        return configuration
    }

    /// A private single-writer store in rollback mode, for example a staging database
    /// that is sealed into a portable file later.
    ///
    /// One connection, `journal_mode=DELETE`, `synchronous=EXTRA` (the directory is
    /// also synced when the journal is deleted), `F_FULLFSYNC` on Apple platforms and
    /// the default 5-second busy timeout. Every setting is read back at open; the
    /// store never falls back to WAL. Change other settings on the returned value as
    /// usual.
    public static func rollbackStore(path: String) -> SQLiteConfiguration {
        var configuration = SQLiteConfiguration(path: path)
        configuration.readerCount = 0
        configuration.journalMode = .delete
        configuration.synchronous = .extra
        configuration.appleFullFSync = true
        return configuration
    }

    /// A private in-memory database (single connection).
    public static func inMemory() -> SQLiteConfiguration {
        var configuration = SQLiteConfiguration(path: ":memory:")
        configuration.storage = .inMemory
        configuration.readerCount = 0
        return configuration
    }

    func validate() throws(SQLiteError) {
        try limits.validate()
        try fileIdentity?.validate()
        do throws(SQLiteError) {
            try operationLimits.validate()
        } catch {
            throw .invalidConfiguration("operationLimits: \(error.reason ?? error.description)")
        }
        guard (0...64).contains(readerCount) else {
            throw .invalidConfiguration("readerCount must be in 0...64")
        }
        guard busyTimeout >= .zero, busyTimeout <= .seconds(600) else {
            throw .invalidConfiguration("busyTimeout must be in 0...600 seconds")
        }
        if journalMode == .delete, case .file = storage, readerCount != 0 {
            throw .invalidConfiguration("journalMode .delete requires readerCount == 0")
        }
        guard walAutoCheckpointPages >= 0 else {
            throw .invalidConfiguration("walAutoCheckpointPages must not be negative")
        }
        switch storage {
        case .inMemory:
            guard readerCount == 0 else {
                throw .invalidConfiguration("an in-memory database requires readerCount == 0")
            }
        case .file(let path):
            guard !path.isEmpty, !path.utf8.contains(0) else {
                throw .invalidConfiguration("the database path must be non-empty and contain no NUL")
            }
            guard path != ":memory:", !path.hasPrefix("file:") else {
                throw .invalidConfiguration("use .inMemory instead of special filenames or URIs")
            }
        }
    }
}
