// SPDX-License-Identifier: Apache-2.0

#if IsolatedEngine
internal import CSQLiteSwiftIsolated
#elseif os(Linux)
internal import CSQLiteSwift
#else
internal import SQLite3
#endif
internal import CSQLiteSwiftSupport

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// How an ``SQLiteSource`` opens its database: a file (``live`` or ``immutable``) or
/// bytes in memory (``image``).
///
/// A struct rather than an enum, so modes can be added in minor releases.
public struct SQLiteSourceMode: Sendable, Hashable, CustomStringConvertible {
    enum Kind: Sendable, Hashable {
        case live
        case immutable
        case image
    }
    let kind: Kind

    /// Read-only access to a database that another connection or process may still
    /// write, in WAL or rollback mode. Reads take shared locks and see one committed
    /// snapshot per ``SQLiteSource/read(limits:_:)``.
    ///
    /// On a WAL database a reader needs the `-wal` and `-shm` files. If they are
    /// missing and can't be created, or can't be read, the open fails with the error
    /// SQLite reports (for example ``SQLiteError/Code/cantOpen``); it never falls back
    /// to reading the main file alone.
    public static let live = SQLiteSourceMode(kind: .live)

    /// A standalone file that nobody changes while the source is open, for example a
    /// sealed artifact. It must be in rollback mode (file header bytes 18 and 19 are
    /// 1); a WAL file is refused with ``SQLiteError/Code/settingMismatch`` before
    /// SQLite opens it.
    ///
    /// SQLite reads it without locks and never creates or reads sidecar files
    /// (`immutable=1`). If the file does change while open, results are undefined; use
    /// ``live`` for files that may change.
    public static let immutable = SQLiteSourceMode(kind: .immutable)

    /// A complete database in memory, from an ``SQLiteImage``, opened read-only with
    /// `sqlite3_deserialize`. Create the configuration with
    /// ``SQLiteSourceConfiguration/init(image:)``.
    ///
    /// The source touches no file at all: no database file, no sidecar, no
    /// temporary file. Like ``immutable``, the image must be in rollback mode; a WAL
    /// header is refused with ``SQLiteError/Code/settingMismatch`` when the image is
    /// created. SQLite never writes, resizes or frees the image's bytes.
    public static let image = SQLiteSourceMode(kind: .image)

    public var description: String {
        switch kind {
        case .live: "live"
        case .immutable: "immutable"
        case .image: "image"
        }
    }
}

/// How to open an ``SQLiteSource``.
///
/// Every source is bounded: it needs a finite timeout and instruction budget for
/// each read, and its row and byte limits are finite. Tighten the defaults to what
/// the acquisition needs.
public struct SQLiteSourceConfiguration: Sendable, Hashable {
    /// The database file. It must exist; a source never creates a file. The file
    /// itself must not be a symbolic link (`SQLITE_OPEN_NOFOLLOW`); directories in
    /// the path are resolved first. Empty for an ``SQLiteSourceMode/image`` source.
    public var path: String
    /// The bytes an ``SQLiteSourceMode/image`` source reads; `nil` for a file. The
    /// mode and this property go together: ``SQLiteSource/open(_:)`` refuses an image
    /// mode without an image and a file mode with one.
    public var image: SQLiteImage?
    /// Whether the file may change while it is open.
    public var mode: SQLiteSourceMode
    /// What SQL may do on the source's connection. Default
    /// ``SQLiteConfinement/readOnly``.
    public var confinement: SQLiteConfinement
    /// The bounds of each ``SQLiteSource/read(limits:_:)``. Both a timeout and an
    /// instruction budget are required. Default: 5 seconds and 500 million
    /// instructions.
    public var operationLimits: SQLiteOperationLimits
    /// Row and byte limits of each query. Default ``SQLiteLimits/init(defaultMaxResultBytes:hardMaxResultBytes:defaultMaxRows:statementCacheCapacity:)``.
    public var limits: SQLiteLimits
    /// How long a ``SQLiteSourceMode/live`` read waits for a lock held by a writer,
    /// within the read's deadline. Default 5 seconds.
    public var busyTimeout: Duration
    /// When set, the file must carry this identity; it is only checked, never
    /// written, and ``SQLiteFileIdentity/adoptsUnmarkedFiles`` doesn't apply. A
    /// mismatch throws ``SQLiteError/Code/fileIdentityMismatch``. Default `nil`.
    public var fileIdentity: SQLiteFileIdentity?

    /// A source for the file at `path` with the defaults described on each property.
    public init(path: String, mode: SQLiteSourceMode) {
        self.path = path
        self.mode = mode
        self.confinement = .readOnly
        self.operationLimits = SQLiteOperationLimits(timeout: .seconds(5), maxInstructions: 500_000_000)
        self.limits = SQLiteLimits()
        self.busyTimeout = .seconds(5)
        self.fileIdentity = nil
        self.image = nil
    }

    /// A source that reads `image` from memory, in ``SQLiteSourceMode/image`` mode,
    /// with the defaults described on each property.
    ///
    /// - Parameter image: The database bytes. The source keeps the image alive until
    ///   it is closed.
    public init(image: SQLiteImage) {
        self.init(path: "", mode: .image)
        self.image = image
    }

    func validate() throws(SQLiteError) {
        try validateOrigin()
        try limits.validate()
        try confinement.validate()
        try fileIdentity?.validate()
        do throws(SQLiteError) {
            try Self.validateFinite(operationLimits)
        } catch {
            throw .invalidConfiguration("operationLimits: \(error.reason ?? error.description)")
        }
        guard busyTimeout >= .zero, busyTimeout <= .seconds(600) else {
            throw .invalidConfiguration("busyTimeout must be in 0...600 seconds")
        }
    }

    private func validateOrigin() throws(SQLiteError) {
        if mode == .image {
            guard image != nil else {
                throw .invalidConfiguration("an image source needs an image; use init(image:)")
            }
            guard path.isEmpty else {
                throw .invalidConfiguration("an image source reads no file; leave path empty")
            }
            return
        }
        guard image == nil else {
            throw .invalidConfiguration("a \(mode) source reads a file; use mode .image for an image")
        }
        guard !path.isEmpty, !path.utf8.contains(0) else {
            throw .invalidConfiguration("the source path must be non-empty and contain no NUL")
        }
        guard path != ":memory:", !path.hasPrefix("file:") else {
            throw .invalidConfiguration("a source needs a file path, not a special filename or URI")
        }
    }

    static func validateFinite(_ limits: SQLiteOperationLimits) throws(SQLiteError) {
        try limits.validate()
        guard limits.timeout != nil, limits.maxInstructions != nil else {
            throw .invalidArgument("a source needs both a timeout and an instruction budget")
        }
    }

    /// The connection settings the shared connection code expects.
    var connectionConfiguration: SQLiteConfiguration {
        var configuration = mode == .image
            ? SQLiteConfiguration.inMemory() : SQLiteConfiguration.singleConnection(path: path)
        configuration.limits = limits
        configuration.operationLimits = operationLimits
        configuration.busyTimeout = busyTimeout
        configuration.appleFullFSync = false
        return configuration
    }
}

/// A database opened read-only on its own: no writer, no migrations, no file
/// creation, no journal-mode change and no other write.
///
/// Use it to acquire data from a database another program produced. Several queries
/// in one ``read(limits:_:)`` see the same snapshot, so related tables are read
/// consistently:
///
/// ```swift
/// let source = try await SQLiteSource.open(SQLiteSourceConfiguration(path: path, mode: .immutable))
/// let (authors, tags) = try await source.read { tx throws(SQLiteError) in
///     (try tx.queryRaw("SELECT id, name FROM authors ORDER BY id", []),
///      try tx.queryRaw("SELECT id, label FROM tags ORDER BY id", []))
/// }
/// await source.close()
/// ```
///
/// The connection is opened with `SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW |
/// SQLITE_OPEN_PRIVATECACHE` and confined by ``SQLiteSourceConfiguration/confinement``
/// (see ``SQLiteConfinement``). It runs its SQLite calls on its own thread and reads
/// one at a time; deadlines, instruction budgets, task cancellation and row and byte
/// limits work as on ``SQLiteDatabase``.
///
/// ## Files a source touches
///
/// - ``SQLiteSourceMode/immutable``: only the database file, read-only and without
///   locks.
/// - ``SQLiteSourceMode/live``: the database file with shared locks and, for a WAL
///   database, its `-wal` and `-shm` files. SQLite may create a missing `-shm` file
///   when the directory is writable; it never writes the database or the WAL.
/// - ``SQLiteSourceMode/image``: no file; SQLite reads the ``SQLiteImage``'s bytes.
/// - Temporary data (sorting, large intermediate results) stays in memory
///   (`temp_store=MEMORY`).
public final class SQLiteSource: Sendable {
    /// The configuration the source was opened with.
    public let configuration: SQLiteSourceConfiguration

    let connection: SQLiteConnection
    let pool = SQLiteSlotPool(capacity: 1)
    private let closeState = SQLiteLocked(CloseState.open)

    private enum CloseState {
        case open
        case closing([CheckedContinuation<Void, Never>])
        case closed
    }

    private init(configuration: SQLiteSourceConfiguration, connection: SQLiteConnection) {
        self.configuration = configuration
        self.connection = connection
    }

    /// Opens the file read-only, applies the confinement and verifies every setting.
    ///
    /// Fails without writing anything: ``SQLiteError/Code/cantOpen`` for a missing
    /// file or a symbolic link, ``SQLiteError/Code/corrupt`` for a file that isn't a
    /// database, ``SQLiteError/Code/settingMismatch`` for a WAL file opened
    /// ``SQLiteSourceMode/immutable`` or a setting that didn't take effect, and
    /// ``SQLiteError/Code/fileIdentityMismatch`` for the wrong file. An
    /// ``SQLiteSourceMode/image`` source fails the same way for an image whose schema
    /// can't be read (``SQLiteError/Code/corrupt``) or that carries the wrong identity.
    ///
    /// - Parameter configuration: The file or image, the mode, the confinement and the limits.
    /// - Returns: The open source. Call ``close()`` when you are done with it.
    /// - Throws: The codes above, and ``SQLiteError/Code/invalidConfiguration`` for an
    ///   unusable configuration.
    public static func open(_ configuration: SQLiteSourceConfiguration) async throws(SQLiteError) -> SQLiteSource {
        try configuration.validate()
        let connection = try SQLiteConnection(
            role: .source(configuration.mode), configuration: configuration.connectionConfiguration,
            confinement: configuration.confinement)
        let token = SQLiteJobToken(
            deadline: configuration.operationLimits.timeout.map { ContinuousClock.now + $0 },
            maxInstructions: configuration.operationLimits.maxInstructions)
        do throws(SQLiteError) {
            try await connection.run(token: token) { (core) throws(SQLiteError) in
                if let image = configuration.image {
                    try core.open()
                    try core.deserialize(image)
                } else {
                    let path = try resolveSourcePath(configuration.path)
                    core.resolvedPath = path
                    let admitted = try admitRegularFile(path, requireRollbackHeader: configuration.mode == .immutable)
                    try core.open()
                    // The file SQLite opened must be the one admitted, not a replacement.
                    try checkSameFile(path, as: admitted)
                }
                try core.configureSource(configuration.confinement)
                // Reads the schema once, so an unusable WAL or a non-database file
                // fails here rather than at the first query.
                _ = try core.scalarInternal("SELECT count(*) FROM sqlite_schema")
                try core.refreshShadowedTableFunctions()
                if let identity = configuration.fileIdentity {
                    try core.verifyFileIdentityReadOnly(identity)
                }
            }
        } catch {
            await connection.shutdown()
            throw error
        }
        return SQLiteSource(configuration: configuration, connection: connection)
    }

    /// Runs `body` in one read transaction: every statement in it sees the same
    /// snapshot.
    ///
    /// Statements the confinement doesn't permit throw
    /// ``SQLiteError/Code/notAuthorized`` before they run.
    ///
    /// - Parameters:
    ///   - limits: Bounds for this call; both a timeout and an instruction budget are
    ///     required. `nil` uses ``SQLiteSourceConfiguration/operationLimits``.
    ///   - body: The reads. It runs on the source's connection thread.
    /// - Returns: What `body` returned.
    /// - Throws: What `body` threw, ``SQLiteError/Code/notAuthorized``,
    ///   ``SQLiteError/Code/deadlineExceeded``, ``SQLiteError/Code/instructionLimitExceeded``,
    ///   ``SQLiteError/Code/interrupted`` and ``SQLiteError/Code/closed``.
    @discardableResult
    public func read<T: Sendable>(
        limits: SQLiteOperationLimits? = nil,
        _ body: @escaping @Sendable (SQLiteTransaction) throws(SQLiteError) -> T
    ) async throws(SQLiteError) -> T {
        let limits = limits ?? configuration.operationLimits
        try SQLiteSourceConfiguration.validateFinite(limits)
        let token = SQLiteJobToken(
            deadline: limits.timeout.map { ContinuousClock.now + $0 }, maxInstructions: limits.maxInstructions)
        let slot = try await pool.acquire(deadline: token.deadline)
        defer { pool.release(slot) }
        return try await connection.run(token: token) { (core) throws(SQLiteError) -> T in
            try core.execInternal("BEGIN DEFERRED")
            // A live file's schema can change between reads; checked in this read's
            // snapshot, before the body's first statement.
            if self.configuration.mode == .live {
                do throws(SQLiteError) {
                    try core.refreshShadowedTableFunctions()
                } catch {
                    core.rollbackIfNeeded()
                    throw error
                }
            }
            let transaction = SQLiteTransaction(core: core, kind: .read)
            defer { transaction.invalidate() }
            do throws(SQLiteError) {
                let value = try body(transaction)
                try core.execFinishing("COMMIT")
                return value
            } catch {
                core.rollbackIfNeeded()
                throw error
            }
        }
    }

    /// Runs `PRAGMA integrity_check` on the source, for example to check a sealed
    /// artifact without opening it read-write. It reads the whole file; the read's
    /// limits apply.
    ///
    /// - Parameters:
    ///   - maxProblems: Stop after this many problems.
    ///   - limits: Bounds for this call, as for ``read(limits:_:)``.
    /// - Returns: The problems SQLite found; ``SQLiteIntegrityReport/isIntact`` when none.
    /// - Throws: ``SQLiteError/Code/invalidArgument`` if `maxProblems` is below 1, and the
    ///   errors of ``read(limits:_:)``.
    public func integrityCheck(
        maxProblems: Int = 100, limits: SQLiteOperationLimits? = nil
    ) async throws(SQLiteError) -> SQLiteIntegrityReport {
        try await check("integrity_check", maxProblems: maxProblems, limits: limits)
    }

    /// Runs `PRAGMA quick_check` on the source: like
    /// ``integrityCheck(maxProblems:limits:)`` without matching indexes to their
    /// tables, so it is much faster.
    ///
    /// - Parameters:
    ///   - maxProblems: Stop after this many problems.
    ///   - limits: Bounds for this call, as for ``read(limits:_:)``.
    /// - Returns: The problems SQLite found; ``SQLiteIntegrityReport/isIntact`` when none.
    /// - Throws: As ``integrityCheck(maxProblems:limits:)``.
    public func quickCheck(
        maxProblems: Int = 100, limits: SQLiteOperationLimits? = nil
    ) async throws(SQLiteError) -> SQLiteIntegrityReport {
        try await check("quick_check", maxProblems: maxProblems, limits: limits)
    }

    private func check(
        _ pragma: String, maxProblems: Int, limits: SQLiteOperationLimits?
    ) async throws(SQLiteError) -> SQLiteIntegrityReport {
        guard maxProblems >= 1 else { throw .invalidArgument("maxProblems must be at least 1") }
        return try await read(limits: limits) { (tx) throws(SQLiteError) -> SQLiteIntegrityReport in
            let rows = try tx.core.integrityRows("PRAGMA \(pragma)(\(maxProblems))")
            return SQLiteIntegrityReport(problems: rows == ["ok"] ? [] : rows)
        }
    }

    /// The settings in force on the source's connection, read back from SQLite.
    public func effectiveSettings() async throws(SQLiteError) -> SQLiteEffectiveSettings {
        let slot = try await pool.acquire()
        defer { pool.release(slot) }
        return try await connection.run { (core) throws(SQLiteError) in try core.effectiveSettings() }
    }

    /// Closes the connection and joins its thread.
    ///
    /// A read already running finishes first; reads waiting for the connection and
    /// all later calls throw ``SQLiteError/Code/closed``. Calling `close()` again
    /// waits for the first close to finish.
    public func close() async {
        enum Step { case perform, wait, done }
        let step: Step = closeState.withLock { state in
            switch state {
            case .open:
                state = .closing([])
                return .perform
            case .closing: return .wait
            case .closed: return .done
            }
        }
        switch step {
        case .done:
            return
        case .wait:
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let finished = closeState.withLock { state -> Bool in
                    if case .closing(var waiters) = state {
                        waiters.append(continuation)
                        state = .closing(waiters)
                        return false
                    }
                    return true
                }
                if finished { continuation.resume() }
            }
        case .perform:
            await pool.drain()
            await connection.shutdown()
            let waiters = closeState.withLock { state -> [CheckedContinuation<Void, Never>] in
                defer { state = .closed }
                if case .closing(let waiters) = state { return waiters }
                return []
            }
            for waiter in waiters { waiter.resume() }
        }
    }

    // MARK: Diagnostics (internal; used by tests)

    var workerExited: Bool { connection.worker.hasExited }

    /// Lifts `query_only` and the authorizer, tries to create a table, restores both
    /// and returns the primary result code of the attempt.
    func unconfinedWriteResult() async throws(SQLiteError) -> Int32 {
        let slot = try await pool.acquire()
        defer { pool.release(slot) }
        return try await connection.run { (core) throws(SQLiteError) -> Int32 in
            let db = try core.handle()
            try core.execInternal("PRAGMA query_only = OFF")
            core.internalStatement = true
            let rc = sqlite3_exec(db, "CREATE TABLE intruder (x)", nil, nil, nil) & 0xFF
            core.internalStatement = false
            try core.execInternal("PRAGMA query_only = ON")
            return rc
        }
    }
}

/// Resolves the directories in `path` (`realpath`), keeping the last component as
/// it is, and refuses a last component that is missing or not a regular file (a
/// symbolic link, directory, FIFO, socket or device).
/// `SQLITE_OPEN_NOFOLLOW` refuses a symbolic link anywhere in the path, and common
/// directories such as macOS's `/var` and `/tmp` are links.
private func resolveSourcePath(_ path: String) throws(SQLiteError) -> String {
    let slash = path.utf8.lastIndex(of: UInt8(ascii: "/"))
    let directory = slash.map { String(path[..<$0]) } ?? "."
    let name = slash.map { String(path[path.index(after: $0)...]) } ?? path
    guard !name.isEmpty, name != ".", name != ".." else {
        throw .invalidConfiguration("the source path must name a file: \(path)")
    }
    guard let resolved = realpath(directory.isEmpty ? "/" : directory, nil) else {
        throw cantOpen("the source directory can't be resolved (errno \(errno)): \(path)")
    }
    defer { free(resolved) }
    let base = String(cString: resolved)
    let full = (base == "/" ? "" : base) + "/" + name
    var info = stat()
    guard lstat(full, &info) == 0 else {
        throw cantOpen("the source file doesn't exist or can't be inspected (errno \(errno)): \(path)")
    }
    // mode_t and the S_IF* constants have different integer types per platform.
    try requireRegular(mode: UInt32(info.st_mode), path: path)
    return full
}

/// Refuses a file type other than a regular file, naming the type.
private func requireRegular(mode: UInt32, path: String) throws(SQLiteError) {
    let type = mode & UInt32(S_IFMT)
    guard type != UInt32(S_IFREG) else { return }
    let name = switch type {
    case UInt32(S_IFLNK): "a symbolic link"
    case UInt32(S_IFDIR): "a directory"
    case UInt32(S_IFIFO): "a FIFO"
    case UInt32(S_IFSOCK): "a socket"
    case UInt32(S_IFCHR), UInt32(S_IFBLK): "a device"
    default: "not a regular file"
    }
    throw cantOpen("the source file is \(name), not a regular file: \(path)")
}

/// A file's device and inode.
private struct AdmittedFile: Equatable {
    let device: UInt64
    let inode: UInt64
}

/// Opens `path` without following a symbolic link and without blocking (a FIFO
/// would otherwise wait for a writer), requires a regular file on the open
/// descriptor and, for an immutable source, a SQLite header in rollback mode
/// (bytes 18 and 19 are 1).
private func admitRegularFile(_ path: String, requireRollbackHeader: Bool) throws(SQLiteError) -> AdmittedFile {
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
        let reason = errno == ELOOP ? "is a symbolic link" : "can't be opened (errno \(errno))"
        throw cantOpen("the source file \(reason): \(path)")
    }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
        throw cantOpen("the source file can't be inspected (errno \(errno)): \(path)")
    }
    try requireRegular(mode: UInt32(info.st_mode), path: path)
    let admitted = AdmittedFile(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    if requireRollbackHeader {
        try checkRollbackHeader(descriptor: descriptor, path: path)
    }
    return admitted
}

/// Requires `path` to still be the regular file admitted before SQLite opened it.
private func checkSameFile(_ path: String, as admitted: AdmittedFile) throws(SQLiteError) {
    var info = stat()
    guard lstat(path, &info) == 0 else {
        throw cantOpen("the source file disappeared while it was opened (errno \(errno)): \(path)")
    }
    try requireRegular(mode: UInt32(info.st_mode), path: path)
    guard AdmittedFile(device: UInt64(info.st_dev), inode: UInt64(info.st_ino)) == admitted else {
        throw cantOpen("the source file was replaced while it was opened: \(path)")
    }
}

private func cantOpen(_ message: String) -> SQLiteError {
    .sqlite(code: SQLiteResultCode(rawValue: SQLITE_CANTOPEN), message: message)
}

/// Reads the first 100 bytes of an open file and requires a SQLite header in
/// rollback mode (bytes 18 and 19 are 1).
private func checkRollbackHeader(descriptor: Int32, path: String) throws(SQLiteError) {
    var header = [UInt8](repeating: 0, count: 100)
    var filled = 0
    while filled < header.count {
        let count = header.withUnsafeMutableBytes { buffer in
            read(descriptor, buffer.baseAddress! + filled, buffer.count - filled)
        }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { break }
        filled += count
    }
    let magic = Array("SQLite format 3".utf8) + [0]
    guard filled == header.count, Array(header[0..<16]) == magic else {
        throw .sqlite(
            code: SQLiteResultCode(rawValue: SQLITE_NOTADB),
            message: "an immutable source must be a non-empty SQLite database file: \(path)")
    }
    guard header[18] == 1, header[19] == 1 else {
        let actual = header[18] == 2 && header[19] == 2 ? "wal" : "header bytes \(header[18])/\(header[19])"
        throw .settingMismatch(setting: "journal_mode", expected: "rollback (header bytes 18/19 = 1)", actual: actual)
    }
}

extension SQLiteConnectionCore {
    /// Records which declared table-valued functions (`json_each`, …) a table or
    /// view of the schema shadows: SQLite then reads that object, and the read
    /// needs table authority rather than function authority.
    func refreshShadowedTableFunctions() throws(SQLiteError) {
        guard let authority, !authority.declaredTableFunctions.isEmpty else { return }
        let db = try handle()
        var statement: OpaquePointer?
        // SQLiteSwift's own fixed statement, also when SQLite prepares it again
        // during a step after a schema change.
        internalStatement = true
        defer { internalStatement = false }
        let rc = sqlite3_prepare_v2(
            db, "SELECT name FROM main.sqlite_schema WHERE type IN ('table', 'view')", -1, &statement, nil)
        guard rc == SQLITE_OK, let statement else { throw error(rc) }
        defer { sqlite3_finalize(statement) }
        var shadowed: Set<SQLiteIdentifierKey> = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw error(step) }
            guard let text = sqlite3_column_text(statement, 0) else { continue }
            let key = SQLiteIdentifierKey(cString: UnsafeRawPointer(text).assumingMemoryBound(to: CChar.self))
            if authority.declaredTableFunctions.contains(key) { shadowed.insert(key) }
        }
        shadowedTableFunctions = shadowed
    }

    /// Applies the confinement's settings to a freshly opened source connection and
    /// reads each one back.
    func configureSource(_ confinement: SQLiteConfinement) throws(SQLiteError) {
        let db = try handle()
        var current: Int32 = -1
        let rc = csqliteswift_db_config_int(UnsafeMutableRawPointer(db), SQLITE_DBCONFIG_DEFENSIVE, 1, &current)
        guard rc == SQLITE_OK else { throw error(rc) }
        guard current == 1 else {
            throw .settingMismatch(setting: "defensive", expected: "1", actual: String(current))
        }
        try execInternal("PRAGMA query_only = ON")
        try execInternal("PRAGMA trusted_schema = OFF")
        try execInternal("PRAGMA temp_store = MEMORY")
        // An image has no file to map: SQLite serves its pages from the buffer and
        // reports no mmap_size at all.
        let mapsFile = role != .source(.image)
        if mapsFile { try execInternal("PRAGMA mmap_size = 0") }
        try verifyPragma("query_only", expected: .integer(1))
        try verifyPragma("trusted_schema", expected: .integer(0))
        try verifyPragma("temp_store", expected: .integer(2))
        if mapsFile { try verifyPragma("mmap_size", expected: .integer(0)) }
        for limit in confinement.engineLimits.entries {
            sqlite3_limit(db, limit.id, Int32(limit.value))
            let effective = Int(sqlite3_limit(db, limit.id, -1))
            guard effective <= limit.value else {
                throw .settingMismatch(setting: "limit.\(limit.name)", expected: String(limit.value), actual: String(effective))
            }
        }
    }

    /// Replaces the empty in-memory `main` database of a freshly opened image source
    /// with `image`, read-only, and keeps the image alive until the connection is
    /// closed. SQLite never writes, resizes or frees the bytes.
    func deserialize(_ image: SQLiteImage) throws(SQLiteError) {
        let db = try handle()
        // Apple's and the vendored SQLite include deserialize; a build without it
        // fails here with a typed error rather than later.
        guard sqlite3_compileoption_used("OMIT_DESERIALIZE") == 0 else {
            throw .invalidConfiguration("this SQLite was built without sqlite3_deserialize (SQLITE_OMIT_DESERIALIZE)")
        }
        retainedImage = image
        // sqlite3_deserialize attaches the image internally; the authorizer permits it.
        internalStatement = true
        defer { internalStatement = false }
        let rc = sqlite3_deserialize(
            db, "main", image.baseAddress, Int64(image.count), Int64(image.count),
            UInt32(SQLITE_DESERIALIZE_READONLY))
        guard rc == SQLITE_OK else { throw error(rc) }
    }

    /// Compares the file with an identity without writing anything.
    func verifyFileIdentityReadOnly(_ identity: SQLiteFileIdentity) throws(SQLiteError) {
        let actualID = try integerPragma("application_id")
        guard actualID == Int64(identity.applicationID) else {
            throw .fileIdentityMismatch(
                setting: "application_id",
                expected: SQLiteFileIdentity.hex(Int64(identity.applicationID)),
                actual: SQLiteFileIdentity.hex(actualID))
        }
        try checkStructure(identity, mismatch: SQLiteError.fileIdentityMismatch)
    }
}
