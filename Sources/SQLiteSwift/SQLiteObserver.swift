// SPDX-License-Identifier: Apache-2.0

/// One database operation, as an observer sees it.
public struct SQLiteOperation: Sendable, Hashable, CustomStringConvertible {
    /// What kind of operation it is. New kinds can be added in minor releases, so
    /// a `switch` over kinds needs a `default` branch.
    public struct Kind: Sendable, Hashable, CustomStringConvertible {
        /// A stable, lowercase name such as `"write"`, suitable as a metric dimension.
        public let name: String

        init(_ name: String) { self.name = name }

        public var description: String { name }

        /// A ``SQLiteDatabase/read(limits:_:)`` call.
        public static let read = Kind("read")
        /// A ``SQLiteDatabase/write(limits:_:)`` or ``SQLiteDatabase/writeOrRollback(limits:_:)`` call.
        public static let write = Kind("write")
        /// A ``SQLiteDatabase/resolveCommit(limits:_:)`` call.
        public static let resolveCommit = Kind("resolve_commit")
        /// A WAL checkpoint.
        public static let checkpoint = Kind("checkpoint")
        /// A ``SQLiteDatabase/backup(to:pagesPerStep:limits:progress:)`` call.
        public static let backup = Kind("backup")
        /// A ``SQLiteDatabase/vacuum(into:limits:)`` call.
        public static let vacuumInto = Kind("vacuum_into")
        /// A full integrity check.
        public static let integrityCheck = Kind("integrity_check")
        /// A quick integrity check.
        public static let quickCheck = Kind("quick_check")
        /// A `PRAGMA optimize` run.
        public static let optimize = Kind("optimize")
        /// An incremental vacuum.
        public static let incrementalVacuum = Kind("incremental_vacuum")
    }

    /// What kind of operation it is.
    public let kind: Kind
    /// The database file, or `":memory:"`.
    public let path: String

    /// Creates an operation description.
    ///
    /// - Parameters:
    ///   - kind: What kind of operation it is.
    ///   - path: The database file, or `":memory:"`.
    public init(kind: Kind, path: String) {
        self.kind = kind
        self.path = path
    }

    public var description: String { "\(kind) \(path)" }
}

/// What an observed operation did and how long it took.
public struct SQLiteOperationReport: Sendable {
    /// How an operation ended.
    ///
    /// The cases are complete; no case will be added.
    public enum Outcome: Sendable {
        /// It finished; a write committed.
        case succeeded
        /// A `writeOrRollback` closure chose to roll back. Nothing was committed.
        case rolledBack
        /// It threw. `commitOutcomeUnknown` is among these; check the error's code.
        case failed(SQLiteError)
    }

    /// The operation this report describes.
    public let operation: SQLiteOperation
    /// The time spent waiting for a connection (and the writer lock) before the work
    /// started. Long waits mean contention.
    public let connectionWait: Duration
    /// The whole operation, including the wait.
    public let duration: Duration
    /// How the operation ended.
    public let outcome: Outcome

    /// Creates a report.
    ///
    /// - Parameters:
    ///   - operation: The operation.
    ///   - connectionWait: The time spent waiting for a connection.
    ///   - duration: The whole operation, including the wait.
    ///   - outcome: How it ended.
    public init(operation: SQLiteOperation, connectionWait: Duration, duration: Duration, outcome: Outcome) {
        self.operation = operation
        self.connectionWait = connectionWait
        self.duration = duration
        self.outcome = outcome
    }
}

/// Watches every operation of a database, for metrics, tracing and logs.
///
/// Set it with ``SQLiteConfiguration/observer``. Both methods run **on the task that
/// called the operation**, before and after it, never on a connection's thread. So
/// task-local values (a tracing context, a task-local logger) are available, and a
/// span can enclose the whole operation:
///
/// ```swift
/// struct Timing: SQLiteObserver {
///     func operationDidFinish(_ report: SQLiteOperationReport, context: Void) {
///         print(report.operation.kind, report.duration)
///     }
/// }
/// ```
///
/// Keep both methods cheap; they run on every operation. They must not call back
/// into the same database.
public protocol SQLiteObserver: Sendable {
    /// Whatever the observer needs to carry from start to finish (a span, a start
    /// time). `Void` if nothing.
    associatedtype Context: Sendable = Void

    /// Called before the operation waits for a connection.
    func operationWillStart(_ operation: SQLiteOperation) -> Context

    /// Called after the operation finished, with the value `operationWillStart`
    /// returned.
    func operationDidFinish(_ report: SQLiteOperationReport, context: Context)
}

extension SQLiteObserver where Context == Void {
    /// Does nothing; observers without a context only implement
    /// ``SQLiteObserver/operationDidFinish(_:context:)``.
    public func operationWillStart(_ operation: SQLiteOperation) {}
}

/// Timing collected while an operation runs, filled in by the operation itself.
struct SQLiteMeasure: Sendable {
    var acquired: ContinuousClock.Instant?
    var rolledBack = false
}

extension SQLiteDatabase {
    /// Runs `body` and reports it to the configured observer, if any.
    func observed<T: Sendable>(
        _ kind: SQLiteOperation.Kind,
        _ body: (inout SQLiteMeasure) async throws(SQLiteError) -> T
    ) async throws(SQLiteError) -> T {
        guard let observer = configuration.observer else {
            var measure = SQLiteMeasure()
            return try await body(&measure)
        }
        return try await observed(by: observer, kind, body)
    }

    private func observed<O: SQLiteObserver, T: Sendable>(
        by observer: O, _ kind: SQLiteOperation.Kind,
        _ body: (inout SQLiteMeasure) async throws(SQLiteError) -> T
    ) async throws(SQLiteError) -> T {
        let operation = SQLiteOperation(kind: kind, path: configuration.path)
        let context = observer.operationWillStart(operation)
        let start = ContinuousClock.now
        var measure = SQLiteMeasure()
        func report(_ outcome: SQLiteOperationReport.Outcome) {
            let end = ContinuousClock.now
            observer.operationDidFinish(
                SQLiteOperationReport(
                    operation: operation, connectionWait: (measure.acquired ?? end) - start,
                    duration: end - start, outcome: outcome),
                context: context)
        }
        do throws(SQLiteError) {
            let value = try await body(&measure)
            report(measure.rolledBack ? .rolledBack : .succeeded)
            return value
        } catch {
            report(.failed(error))
            throw error
        }
    }
}

extension SQLiteDatabase {
    /// Makes the next `COMMIT` on the writer fail after its transaction ended, so the
    /// write reports ``SQLiteError/Code/commitOutcomeUnknown`` (nothing is durable).
    /// For `SQLiteSwiftTesting`'s fault injection only.
    package func armUnknownCommitOutcomeForTesting() async throws(SQLiteError) {
        let slot = try await writerPool.acquire()
        defer { writerPool.release(slot) }
        try await writer.run { (core) throws(SQLiteError) in core.failNextCommitForTesting = true }
    }
}

/// Several observers as one, for example metrics, tracing and logs together.
///
/// ```swift
/// configuration.observer = SQLiteObservers(metrics, tracing, logging)
/// ```
///
/// They start in order and finish in reverse order, like nested scopes.
public struct SQLiteObservers: SQLiteObserver {
    /// The observers, in the order they start.
    public let observers: [any SQLiteObserver]

    /// Combines observers.
    ///
    /// - Parameter observers: The observers, in the order they start.
    public init(_ observers: any SQLiteObserver...) {
        self.observers = observers
    }

    /// Combines an array of observers.
    ///
    /// - Parameter observers: The observers, in the order they start.
    public init(_ observers: [any SQLiteObserver]) {
        self.observers = observers
    }

    /// Starts every observer in order and keeps their contexts.
    public func operationWillStart(_ operation: SQLiteOperation) -> [any Sendable] {
        observers.map { Self.start($0, operation) }
    }

    /// Finishes every observer in reverse order, each with its own context.
    public func operationDidFinish(_ report: SQLiteOperationReport, context: [any Sendable]) {
        for (observer, value) in zip(observers, context).reversed() {
            Self.finish(observer, report, value)
        }
    }

    private static func start<O: SQLiteObserver>(_ observer: O, _ operation: SQLiteOperation) -> any Sendable {
        observer.operationWillStart(operation)
    }

    private static func finish<O: SQLiteObserver>(_ observer: O, _ report: SQLiteOperationReport, _ value: any Sendable) {
        guard let context = value as? O.Context else { return }
        observer.operationDidFinish(report, context: context)
    }
}
