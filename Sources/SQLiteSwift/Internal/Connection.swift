// SPDX-License-Identifier: Apache-2.0

#if IsolatedEngine
internal import CSQLiteSwiftIsolated
#elseif os(Linux)
internal import CSQLiteSwift
#else
internal import SQLite3
#endif
internal import CSQLiteSwiftSupport
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The result of the one-time `sqlite3_initialize()`. Swift initializes a global
/// constant exactly once, thread-safely, on first use.
private let sqliteInitialization: Int32 = sqlite3_initialize()

enum ConnectionRole: Sendable, Equatable {
    case writer
    case reader(Int)
    /// A short-lived read-only connection for ``SQLiteDatabase/resolveCommit(limits:_:)``.
    case probe
    /// A short-lived read-write connection for maintenance that must not occupy the
    /// writer (``SQLiteDatabase/vacuum(into:limits:)``). It never creates the file.
    case maintenance
    /// The one connection of an ``SQLiteSource``: read-only, never creates the file,
    /// never writes, opened in the given mode.
    case source(SQLiteSourceMode)

    var threadName: String {
        switch self {
        case .writer: "sqliteswift.w"
        case .reader(let index): "sqliteswift.r\(index)"
        case .probe: "sqliteswift.p"
        case .maintenance: "sqliteswift.m"
        case .source: "sqliteswift.s"
        }
    }
}

/// The stop state and limits of one job run on a connection.
///
/// The first reason to stop (cancellation, deadline or instruction budget) is latched
/// and never replaced, so the error reports the first cause.
final class SQLiteJobToken: Sendable {
    enum StopCause: UInt8 {
        case none = 0, cancelled, deadline, instructions
    }

    private let cause = Atomic<UInt8>(StopCause.none.rawValue)
    let deadline: ContinuousClock.Instant?
    let maxInstructions: Int?

    init(deadline: ContinuousClock.Instant? = nil, maxInstructions: Int? = nil) {
        self.deadline = deadline
        self.maxInstructions = maxInstructions
    }

    /// Latches `stop` unless another cause was latched first.
    func latch(_ stop: StopCause) {
        _ = cause.compareExchange(
            expected: StopCause.none.rawValue, desired: stop.rawValue, ordering: .sequentiallyConsistent)
    }

    func cancel() { latch(.cancelled) }

    var stopCause: StopCause {
        StopCause(rawValue: cause.load(ordering: .sequentiallyConsistent)) ?? .none
    }

    var isStopped: Bool { stopCause != .none }

    /// Latches `.deadline` if the deadline has passed. Returns whether it has.
    @discardableResult
    func checkDeadline(now: ContinuousClock.Instant = .now) -> Bool {
        guard let deadline, now >= deadline else { return false }
        latch(.deadline)
        return true
    }

    /// The error for the latched cause, or `nil`.
    var stopError: SQLiteError? {
        switch stopCause {
        case .none: nil
        case .cancelled: .interrupted
        case .deadline: .deadlineExceeded
        case .instructions: .instructionLimitExceeded(limit: maxInstructions ?? 0)
        }
    }
}

/// A SQLite handle that may be passed to `sqlite3_interrupt` from another thread.
struct InterruptibleHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

struct InterruptState: Sendable {
    /// The job that may be interrupted. Nil during transaction cleanup.
    var current: SQLiteJobToken?
    var handle: InterruptibleHandle?
}

/// The SQLite connection handle and everything that must be used only on the
/// connection's worker thread.
final class SQLiteConnectionCore: @unchecked Sendable {
    let role: ConnectionRole
    let configuration: SQLiteConfiguration
    private(set) var db: OpaquePointer?
    let cache: SQLiteStatementCache
    /// The job running right now (worker thread only).
    var activeToken: SQLiteJobToken?
    /// Set while SQLiteSwift runs its own statements (transaction control, pragmas
    /// and their readback); the authorizer permits them.
    var internalStatement = false
    /// The default-deny policy of a confined connection, or `nil`.
    let confinement: SQLiteConfinement?
    /// The confinement as the authorizer checks it, or `nil`.
    let authority: SQLiteConfinement.Authority?
    /// Declared table-valued function names that a table or view of the schema
    /// shadows (worker thread only); reading them needs table authority.
    var shadowedTableFunctions: Set<SQLiteIdentifierKey> = []
    /// The action the authorizer refused last (worker thread only), for the error.
    var lastDenial: String?
    /// The path a source opens instead of the configured one, with the directories
    /// in it resolved (worker thread only).
    var resolvedPath: String?
    /// The image an image source deserialized; kept until the handle is closed,
    /// because SQLite reads its bytes in place.
    var retainedImage: SQLiteImage?
    private var busyStart = ContinuousClock.now
    /// VM instructions the active job has used, in steps of the check interval.
    var instructionsUsed = 0
    /// While `true`, the progress handler never stops a statement (commit, rollback).
    var budgetSuspended = false
    /// Shared with other threads; guards `sqlite3_interrupt`.
    let interrupt = SQLiteLocked(InterruptState())

    init(role: ConnectionRole, configuration: SQLiteConfiguration, confinement: SQLiteConfinement? = nil) {
        self.role = role
        self.configuration = configuration
        self.confinement = confinement
        self.authority = confinement.map(SQLiteConfinement.Authority.init)
        self.cache = SQLiteStatementCache(capacity: configuration.limits.statementCacheCapacity)
    }

    // MARK: Open and close

    static func openFlags(role: ConnectionRole, configuration: SQLiteConfiguration) -> Int32 {
        var flags: Int32 = SQLITE_OPEN_EXRESCODE
        switch role {
        case .writer: flags |= SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        case .reader, .probe: flags |= SQLITE_OPEN_READONLY
        case .maintenance: flags |= SQLITE_OPEN_READWRITE
        case .source(let mode):
            flags |= SQLITE_OPEN_READONLY | SQLITE_OPEN_PRIVATECACHE
            if mode != .image { flags |= SQLITE_OPEN_NOFOLLOW }
            if mode == .immutable { flags |= SQLITE_OPEN_URI }
        }
        if case .inMemory = configuration.storage {
            flags |= SQLITE_OPEN_MEMORY
        }
        #if os(iOS)
        if let protection = configuration.fileProtection {
            flags |= protection.openFlag
        }
        #endif
        return flags
    }

    var path: String {
        switch configuration.storage {
        case .file(let path): path
        case .inMemory: ":memory:"
        }
    }

    /// The name passed to `sqlite3_open_v2`: the path, or for an immutable source a
    /// URI that SQLiteSwift builds itself (never one the caller passes).
    var openName: String {
        let path = resolvedPath ?? self.path
        guard case .source(.immutable) = role else { return path }
        return "file:" + percentEncodedPath(path) + "?immutable=1"
    }

    func open() throws(SQLiteError) {
        // Initialize SQLite once, before connections on several threads open at the
        // same time; SQLite's implicit initialization inside sqlite3_open_v2 is racy.
        guard sqliteInitialization == SQLITE_OK else {
            throw SQLiteError.make(code: sqliteInitialization, message: "sqlite3_initialize failed")
        }
        var handle: OpaquePointer?
        let flags = Self.openFlags(role: role, configuration: configuration)
        let rc = sqlite3_open_v2(openName, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open database"
            sqlite3_close_v2(handle)
            throw SQLiteError.make(code: rc, message: message)
        }
        db = handle
        sqlite3_extended_result_codes(handle, 1)
        let context = Unmanaged.passUnretained(self).toOpaque()
        sqlite3_busy_handler(handle, busyCallback, context)
        sqlite3_set_authorizer(handle, authorizerCallback, context)
        sqlite3_progress_handler(
            handle, Int32(SQLiteOperationLimits.instructionCheckInterval), progressCallback, context)
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, Int32(configuration.limits.hardMaxResultBytes))
        let interruptible = InterruptibleHandle(pointer: handle)
        interrupt.withLock { $0.handle = interruptible }
    }

    /// Finalizes cached statements and closes the handle.
    func close() {
        cache.finalizeAll()
        interrupt.withLock { $0.handle = nil }
        if let db {
            sqlite3_close_v2(db)
        }
        db = nil
        retainedImage = nil
    }

    // MARK: Errors

    func error(_ code: Int32) -> SQLiteError {
        let primary = code & 0xFF
        if primary == SQLITE_BUSY || primary == SQLITE_INTERRUPT, let stop = activeToken?.stopError {
            return stop
        }
        // A refused action fails with SQLITE_AUTH, a refused function with SQLITE_ERROR
        // ("not authorized to use function"); both only after the authorizer refused.
        if primary == SQLITE_AUTH || primary == SQLITE_ERROR, confinement != nil, let denial = lastDenial {
            lastDenial = nil
            return .notAuthorized(denial)
        }
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
        return SQLiteError.make(code: code, message: message)
    }

    /// The error the active job must stop with (cancelled, past its deadline or over
    /// its instruction budget), or `nil`.
    func pendingStop() -> SQLiteError? {
        guard let token = activeToken else { return nil }
        token.checkDeadline()
        return token.stopError
    }

    func checkStop() throws(SQLiteError) {
        if let stop = pendingStop() { throw stop }
    }

    /// Finish transaction control without a progress stop or a late sqlite3_interrupt.
    /// Cancellation latches the token before taking the interrupt lock. The worker
    /// can already be rolling back when the cancellation handler reaches that lock.
    func execFinishing(_ sql: String) throws(SQLiteError) {
        let current = interrupt.withLock { state in
            let token = state.current
            state.current = nil
            return token
        }
        budgetSuspended = true
        defer {
            budgetSuspended = false
            // A savepoint may be followed by more work in this same job.
            interrupt.withLock { $0.current = current }
        }
        try execInternal(sql)
    }

    func handle() throws(SQLiteError) -> OpaquePointer {
        guard let db else { throw .closed }
        return db
    }

    // MARK: Busy handling

    fileprivate func onBusy(attempt: Int32) -> Int32 {
        let now = ContinuousClock.now
        if attempt == 0 { busyStart = now }
        var remaining = configuration.busyTimeout - (now - busyStart)
        if let token = activeToken {
            if token.isStopped || token.checkDeadline(now: now) { return 0 }
            if let deadline = token.deadline { remaining = min(remaining, deadline - now) }
        }
        guard remaining > .zero else { return 0 }
        let backoffMS: [Int64] = [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100]
        let stepMS = backoffMS[min(Int(attempt), backoffMS.count - 1)]
        let step = min(Duration.milliseconds(stepMS), remaining)
        let (seconds, attoseconds) = step.components
        let micros = seconds * 1_000_000 + attoseconds / 1_000_000_000_000
        usleep(UInt32(clamping: max(micros, 1)))
        return 1
    }

    fileprivate func onProgress() -> Int32 {
        guard !budgetSuspended, let token = activeToken else { return 0 }
        if token.isStopped { return 1 }
        instructionsUsed += SQLiteOperationLimits.instructionCheckInterval
        if let max = token.maxInstructions, instructionsUsed > max {
            token.latch(.instructions)
            return 1
        }
        return token.checkDeadline() ? 1 : 0
    }

    fileprivate func authorize(
        action: Int32, _ firstC: UnsafePointer<CChar>?, _ secondC: UnsafePointer<CChar>?,
        database databaseC: UnsafePointer<CChar>?, accessor accessorC: UnsafePointer<CChar>?
    ) -> Int32 {
        if internalStatement { return SQLITE_OK }
        guard let authority else {
            // SQLITE_TRANSACTION: BEGIN/COMMIT/ROLLBACK are owned by SQLiteSwift.
            return action == SQLITE_TRANSACTION ? SQLITE_DENY : SQLITE_OK
        }
        // Identifiers are compared by their bytes, never as Swift strings: SQLite
        // treats canonically equivalent spellings as different names.
        let firstKey = firstC.map(SQLiteIdentifierKey.init(cString:))
        if authority.permits(
            action: action, firstKey, secondC.map(SQLiteIdentifierKey.init(cString:)),
            database: databaseC.map(SQLiteIdentifierKey.init(cString:)),
            accessor: accessorC.map(SQLiteIdentifierKey.init(cString:)), shadowed: shadowedTableFunctions
        ) {
            return SQLITE_OK
        }
        let first = firstC.map { String(cString: $0) }
        let second = secondC.map { String(cString: $0) }
        let database = databaseC.map { String(cString: $0) }
        var denial = authorizerActionName(action)
        switch action {
        case SQLITE_READ: denial += " of table \(first ?? "?")" + (database.map { $0 == "main" ? "" : " in schema \($0)" } ?? "")
        case SQLITE_FUNCTION: denial += " of \(second ?? "?")()"
        case SQLITE_PRAGMA: denial += " \(first ?? "?")"
        case SQLITE_ATTACH: denial += " \(first ?? "")"
        case SQLITE_INSERT, SQLITE_UPDATE, SQLITE_DELETE: denial += " on \(first ?? "?")"
        default: break
        }
        // CREATE, DROP and ALTER first ask to write SQLite's schema table, and stop there.
        if (action == SQLITE_INSERT || action == SQLITE_UPDATE || action == SQLITE_DELETE),
           let table = first, let firstKey, firstKey.hasPrefix(sqliteTablePrefix) {
            denial = "schema change (\(authorizerActionName(action)) on \(table))"
        }
        if lastDenial == nil {
            lastDenial = denial + " is not permitted by the connection's confinement"
        }
        return SQLITE_DENY
    }

    // MARK: Internal statements

    /// Runs SQLiteSwift's own SQL (transaction control, pragmas). Not cached and not
    /// subject to the cancellation check.
    func execInternal(_ sql: String) throws(SQLiteError) {
        let db = try handle()
        internalStatement = true
        defer { internalStatement = false }
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw error(rc) }
    }

    /// Runs SQLiteSwift's own single-row query and returns the first column.
    func scalarInternal(_ sql: String) throws(SQLiteError) -> SQLiteValue {
        let db = try handle()
        var statement: OpaquePointer?
        internalStatement = true
        let rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        internalStatement = false
        guard rc == SQLITE_OK, let statement else { throw error(rc) }
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        switch step {
        case SQLITE_ROW: return Self.columnValue(statement, 0)
        case SQLITE_DONE: return .null
        default: throw error(step)
        }
    }

    /// Test hook: makes the next `commitTransaction()` fail after the transaction
    /// ended (a commit hook turns the COMMIT into a rollback). Worker thread only.
    var failNextCommitForTesting = false

    /// Commits the open transaction and reports the outcome truthfully.
    ///
    /// - If `COMMIT` fails while the transaction is still open on this connection, no
    ///   commit happened: the transaction is rolled back and the error is thrown as is.
    /// - If `COMMIT` fails and the transaction is no longer open, SQLiteSwift cannot know
    ///   whether it became durable: ``SQLiteError/Code/commitOutcomeUnknown``.
    func commitTransaction() throws(SQLiteError) {
        let db = try handle()
        let injectFailure = failNextCommitForTesting
        failNextCommitForTesting = false
        if injectFailure {
            sqlite3_commit_hook(db, rejectingCommitHook, nil)
        }
        defer {
            if injectFailure { sqlite3_commit_hook(db, nil, nil) }
        }
        do throws(SQLiteError) {
            try execFinishing("COMMIT")
        } catch {
            if sqlite3_get_autocommit(db) == 0 {
                rollbackIfNeeded()
                throw error
            }
            throw .commitOutcomeUnknown(error)
        }
    }

    var isAutocommit: Bool {
        guard let db else { return true }
        return sqlite3_get_autocommit(db) != 0
    }

    /// Rolls back an open transaction, ignoring errors (used on failure paths).
    func rollbackIfNeeded() {
        guard let db, sqlite3_get_autocommit(db) == 0 else { return }
        try? execFinishing("ROLLBACK")
    }

    // MARK: User statements

    /// Prepares exactly one statement, from the cache if possible.
    func prepare(_ sql: String, cached: Bool) throws(SQLiteError) -> (statement: OpaquePointer, isCached: Bool) {
        let db = try handle()
        lastDenial = nil
        if cached, let statement = cache.lookup(sql) {
            return (statement, true)
        }
        var statement: OpaquePointer?
        var trailingSQL = false
        let flags = UInt32(cached && cache.capacity > 0 ? SQLITE_PREPARE_PERSISTENT : 0)
        let rc = sql.withCString { start -> Int32 in
            var tail: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v3(db, start, -1, flags, &statement, &tail)
            if rc == SQLITE_OK, var cursor = tail {
                while cursor.pointee != 0 {
                    let byte = UInt8(bitPattern: cursor.pointee)
                    if byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x3B {
                        trailingSQL = true
                        break
                    }
                    cursor += 1
                }
            }
            return rc
        }
        guard rc == SQLITE_OK else { throw error(rc) }
        guard let statement else { throw .invalidArgument("the SQL contains no statement") }
        if trailingSQL {
            sqlite3_finalize(statement)
            throw .invalidArgument("expected exactly one SQL statement; use executeScript for several")
        }
        if cached, cache.insert(sql, statement) {
            return (statement, true)
        }
        return (statement, false)
    }

    func release(_ statement: OpaquePointer, isCached: Bool) {
        if isCached {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        } else {
            sqlite3_finalize(statement)
        }
    }

    func bind(_ values: [SQLiteValue], to statement: OpaquePointer) throws(SQLiteError) {
        try checkParameterCount(values.count, statement)
        let hardCap = configuration.limits.hardMaxResultBytes
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null: rc = sqlite3_bind_null(statement, index)
            case .integer(let v): rc = sqlite3_bind_int64(statement, index, v)
            case .real(let v): rc = sqlite3_bind_double(statement, index, v)
            case .text(let s):
                let count = s.utf8.count
                guard count <= hardCap else { throw .resultTooLarge(limit: hardCap) }
                rc = s.withCString { sqlite3_bind_text(statement, index, $0, Int32(count), Self.transient) }
            case .blob(let bytes):
                rc = try Self.bindBytes(bytes, text: false, statement, index, hardCap: hardCap)
            }
            guard rc == SQLITE_OK else { throw error(rc) }
        }
    }

    func bind(_ values: [SQLiteRawValue], to statement: OpaquePointer) throws(SQLiteError) {
        try checkParameterCount(values.count, statement)
        let hardCap = configuration.limits.hardMaxResultBytes
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null: rc = sqlite3_bind_null(statement, index)
            case .integer(let v): rc = sqlite3_bind_int64(statement, index, v)
            case .real(let v): rc = sqlite3_bind_double(statement, index, v)
            case .text(let bytes): rc = try Self.bindBytes(bytes, text: true, statement, index, hardCap: hardCap)
            case .blob(let bytes): rc = try Self.bindBytes(bytes, text: false, statement, index, hardCap: hardCap)
            }
            guard rc == SQLITE_OK else { throw error(rc) }
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func checkParameterCount(_ count: Int, _ statement: OpaquePointer) throws(SQLiteError) {
        let expected = Int(sqlite3_bind_parameter_count(statement))
        guard count == expected else {
            throw .invalidArgument("the statement has \(expected) parameters but \(count) values were bound")
        }
    }

    /// Binds bytes as TEXT or BLOB with an explicit length, so embedded NUL bytes and
    /// invalid UTF-8 are kept.
    private static func bindBytes(
        _ bytes: [UInt8], text: Bool, _ statement: OpaquePointer, _ index: Int32, hardCap: Int
    ) throws(SQLiteError) -> Int32 {
        guard bytes.count <= hardCap else { throw .resultTooLarge(limit: hardCap) }
        if bytes.isEmpty {
            return text ? sqlite3_bind_text(statement, index, "", 0, transient) : sqlite3_bind_zeroblob(statement, index, 0)
        }
        return bytes.withUnsafeBytes { buffer -> Int32 in
            if text {
                return sqlite3_bind_text(
                    statement, index, buffer.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(buffer.count), transient)
            }
            return sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(buffer.count), transient)
        }
    }

    static func columnValue(_ statement: OpaquePointer, _ index: Int32) -> SQLiteValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            guard let pointer = sqlite3_column_text(statement, index) else { return .text("") }
            let count = Int(sqlite3_column_bytes(statement, index))
            return .text(String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self))
        case SQLITE_BLOB:
            guard let pointer = sqlite3_column_blob(statement, index) else { return .blob([]) }
            let count = Int(sqlite3_column_bytes(statement, index))
            return .blob(Array(UnsafeRawBufferPointer(start: pointer, count: count)))
        default:
            return .null
        }
    }

    static func rawColumnValue(_ statement: OpaquePointer, _ index: Int32) -> SQLiteRawValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            // sqlite3_column_text first, then sqlite3_column_bytes (SQLite's documented order).
            guard let pointer = sqlite3_column_text(statement, index) else { return .text([]) }
            let count = Int(sqlite3_column_bytes(statement, index))
            return .text(Array(UnsafeBufferPointer(start: pointer, count: count)))
        case SQLITE_BLOB:
            guard let pointer = sqlite3_column_blob(statement, index) else { return .blob([]) }
            let count = Int(sqlite3_column_bytes(statement, index))
            return .blob(Array(UnsafeRawBufferPointer(start: pointer, count: count)))
        default:
            return .null
        }
    }

    /// Steps a bound statement to completion within the given row and byte limits.
    func collectRows(_ statement: OpaquePointer, maxRows: Int, maxBytes: Int) throws(SQLiteError) -> [SQLiteRow] {
        try collect(statement, maxRows: maxRows, maxBytes: maxBytes, decode: Self.columnValue) {
            SQLiteRow(columnNames: $0, values: $1)
        }
    }

    /// Like ``collectRows(_:maxRows:maxBytes:)``, keeping the exact stored bytes.
    func collectRawRows(_ statement: OpaquePointer, maxRows: Int, maxBytes: Int) throws(SQLiteError) -> [SQLiteRawRow] {
        try collect(statement, maxRows: maxRows, maxBytes: maxBytes, decode: Self.rawColumnValue) {
            SQLiteRawRow(columnNames: $0, values: $1)
        }
    }

    private func collect<Value, Row>(
        _ statement: OpaquePointer, maxRows: Int, maxBytes: Int,
        decode: (OpaquePointer, Int32) -> Value,
        makeRow: ([String], [Value]) -> Row
    ) throws(SQLiteError) -> [Row] {
        let columnCount = sqlite3_column_count(statement)
        var names: [String] = []
        names.reserveCapacity(Int(columnCount))
        for index in 0..<columnCount {
            names.append(sqlite3_column_name(statement, index).map { String(cString: $0) } ?? "")
        }
        var rows: [Row] = []
        var totalBytes = 0
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw error(rc) }
            guard rows.count < maxRows else { throw .rowLimitExceeded(limit: maxRows) }
            var values: [Value] = []
            values.reserveCapacity(Int(columnCount))
            for index in 0..<columnCount {
                let type = sqlite3_column_type(statement, index)
                let size: Int
                switch type {
                case SQLITE_TEXT, SQLITE_BLOB: size = Int(sqlite3_column_bytes(statement, index))
                case SQLITE_INTEGER, SQLITE_FLOAT: size = 8
                default: size = 0
                }
                totalBytes += size
                guard totalBytes <= maxBytes else { throw .resultTooLarge(limit: maxBytes) }
                values.append(decode(statement, index))
            }
            rows.append(makeRow(names, values))
        }
        return rows
    }
}

private func rejectingCommitHook(_: UnsafeMutableRawPointer?) -> Int32 {
    1
}

private func progressCallback(_ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let context else { return 0 }
    return Unmanaged<SQLiteConnectionCore>.fromOpaque(context).takeUnretainedValue().onProgress()
}

private func busyCallback(_ context: UnsafeMutableRawPointer?, _ attempt: Int32) -> Int32 {
    guard let context else { return 0 }
    return Unmanaged<SQLiteConnectionCore>.fromOpaque(context).takeUnretainedValue().onBusy(attempt: attempt)
}

private func authorizerCallback(
    _ context: UnsafeMutableRawPointer?,
    _ action: Int32,
    _ first: UnsafePointer<CChar>?,
    _ second: UnsafePointer<CChar>?,
    _ database: UnsafePointer<CChar>?,
    _ accessor: UnsafePointer<CChar>?
) -> Int32 {
    guard let context else { return SQLITE_DENY }
    let core = Unmanaged<SQLiteConnectionCore>.fromOpaque(context).takeUnretainedValue()
    guard core.authority != nil, !core.internalStatement else {
        // Unconfined connections only need the action; skip the identifier copies.
        return core.authorize(action: action, nil, nil, database: nil, accessor: nil)
    }
    return core.authorize(action: action, first, second, database: database, accessor: accessor)
}

/// Percent-encodes a path for a `file:` URI: everything but unreserved characters
/// and `/` is encoded, so `?`, `#` and `%` in a file name can't change the URI.
func percentEncodedPath(_ path: String) -> String {
    var result = ""
    for byte in path.utf8 {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E, 0x2F:
            result.unicodeScalars.append(Unicode.Scalar(byte))
        default:
            let hex = Array("0123456789ABCDEF".utf8)
            result += "%" + String(decoding: [hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]], as: UTF8.self)
        }
    }
    return result
}

/// One connection: a SQLite handle plus the dedicated thread that uses it.
final class SQLiteConnection: Sendable {
    let core: SQLiteConnectionCore
    let worker: SQLiteWorkerThread

    init(
        role: ConnectionRole, configuration: SQLiteConfiguration, confinement: SQLiteConfinement? = nil
    ) throws(SQLiteError) {
        core = SQLiteConnectionCore(role: role, configuration: configuration, confinement: confinement)
        worker = try SQLiteWorkerThread(name: role.threadName)
    }

    deinit {
        // A database that was not closed: close the handle on its own thread, then join.
        let core = self.core
        worker.enqueue { core.close() }
        worker.stopAndJoin()
    }

    /// Runs `body` on this connection's thread and waits for it without blocking the
    /// cooperative pool. Task cancellation latches the job's stop cause and calls
    /// `sqlite3_interrupt` if the job is running. The token's deadline and
    /// instruction budget are enforced by the busy and progress handlers.
    func run<T: Sendable>(
        token: SQLiteJobToken = SQLiteJobToken(),
        _ body: @escaping @Sendable (SQLiteConnectionCore) throws(SQLiteError) -> T
    ) async throws(SQLiteError) -> T {
        let core = self.core
        let result: Result<T, SQLiteError> = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<T, SQLiteError>, Never>) in
                let accepted = worker.enqueue {
                    core.interrupt.withLock { $0.current = token }
                    core.activeToken = token
                    core.instructionsUsed = 0
                    let outcome: Result<T, SQLiteError>
                    token.checkDeadline()
                    if let stop = token.stopError {
                        outcome = .failure(stop)
                    } else {
                        outcome = Result { () throws(SQLiteError) -> T in try body(core) }
                    }
                    core.activeToken = nil
                    core.interrupt.withLock { $0.current = nil }
                    continuation.resume(returning: outcome)
                }
                if !accepted {
                    continuation.resume(returning: .failure(.closed))
                }
            }
        } onCancel: {
            token.cancel()
            core.interrupt.withLock { state in
                if state.current === token, let handle = state.handle {
                    sqlite3_interrupt(handle.pointer)
                }
            }
        }
        return try result.get()
    }

    /// Closes the handle on the worker thread and joins the thread.
    func shutdown() async {
        let core = self.core
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let accepted = worker.enqueue {
                core.close()
                continuation.resume()
            }
            if !accepted { continuation.resume() }
        }
        worker.stopAndJoin()
    }
}
