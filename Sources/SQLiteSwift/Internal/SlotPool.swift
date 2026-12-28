// SPDX-License-Identifier: Apache-2.0

/// A fixed set of slots (connection indexes) handed out one caller at a time.
///
/// Callers wait in FIFO order. A waiting caller whose task is cancelled leaves the
/// queue with ``SQLiteError/Code/interrupted``. ``drain()`` closes the pool: waiters fail
/// with ``SQLiteError/Code/closed`` and it returns once every slot is back.
///
/// Continuations are resumed only after the lock is released. Resuming one takes its
/// task's internal lock, and a cancellation handler runs with that lock held and takes
/// this one, so resuming under the lock can deadlock.
final class SQLiteSlotPool: Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Result<Int, SQLiteError>, Never>
    }

    private struct State: Sendable {
        var free: [Int]
        var waiters: [Waiter] = []
        var nextID: UInt64 = 0
        var closed = false
        var drainWaiter: CheckedContinuation<Void, Never>?
        let capacity: Int
    }

    private let state: SQLiteLocked<State>

    init(capacity: Int) {
        state = SQLiteLocked(State(free: Array((0..<capacity).reversed()), capacity: capacity))
    }

    /// The number of slots currently handed out (for tests and diagnostics).
    var inUse: Int {
        state.withLock { $0.capacity - $0.free.count }
    }

    /// The number of callers waiting for a slot (for tests and diagnostics).
    var waiting: Int {
        state.withLock { $0.waiters.count }
    }

    func acquire() async throws(SQLiteError) -> Int {
        try await acquireResult().get()
    }

    /// Waits for a slot until `deadline`, then fails with
    /// ``SQLiteError/Code/deadlineExceeded``. Task cancellation still fails with
    /// ``SQLiteError/Code/interrupted``.
    func acquire(deadline: ContinuousClock.Instant?) async throws(SQLiteError) -> Int {
        guard let deadline else { return try await acquire() }
        guard ContinuousClock.now < deadline else { throw .deadlineExceeded }
        enum Event: Sendable {
            case acquired(Result<Int, SQLiteError>)
            case timedOut
            case timerCancelled
        }
        let result: Result<Int, SQLiteError> = await withTaskGroup(of: Event.self) { group in
            group.addTask { .acquired(await self.acquireResult()) }
            group.addTask {
                do {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    return .timedOut
                } catch {
                    return .timerCancelled
                }
            }
            var outcome: Result<Int, SQLiteError>?
            var timedOut = false
            for await event in group {
                switch event {
                case .acquired(let acquired):
                    if timedOut {
                        // The slot arrived after the deadline fired: give it back.
                        if case .success(let slot) = acquired { release(slot) }
                        outcome = .failure(.deadlineExceeded)
                    } else {
                        outcome = acquired
                    }
                    group.cancelAll()
                case .timedOut:
                    if outcome == nil {
                        timedOut = true
                        group.cancelAll()
                    }
                case .timerCancelled:
                    break
                }
            }
            return outcome ?? .failure(.interrupted)
        }
        return try result.get()
    }

    private func acquireResult() async -> Result<Int, SQLiteError> {
        let id = state.withLock { state -> UInt64 in
            state.nextID += 1
            return state.nextID
        }
        let result: Result<Int, SQLiteError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Result<Int, SQLiteError>? in
                    if state.closed { return .failure(.closed) }
                    if Task.isCancelled { return .failure(.interrupted) }
                    if let slot = state.free.popLast() { return .success(slot) }
                    state.waiters.append(Waiter(id: id, continuation: continuation))
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(returning: .failure(.interrupted))
        }
        return result
    }

    func release(_ slot: Int) {
        let (waiter, drain) = state.withLock { state -> (Waiter?, CheckedContinuation<Void, Never>?) in
            if !state.closed, !state.waiters.isEmpty {
                return (state.waiters.removeFirst(), nil)  // the slot passes on; stays in use
            }
            state.free.append(slot)
            guard state.closed, state.free.count == state.capacity else { return (nil, nil) }
            defer { state.drainWaiter = nil }
            return (nil, state.drainWaiter)
        }
        waiter?.continuation.resume(returning: .success(slot))
        drain?.resume()
    }

    /// Closes the pool and waits until every slot has been released.
    func drain() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (waiters, isDrained) = state.withLock { state -> ([Waiter], Bool) in
                state.closed = true
                let waiters = state.waiters
                state.waiters.removeAll()
                let isDrained = state.free.count == state.capacity
                if !isDrained { state.drainWaiter = continuation }
                return (waiters, isDrained)
            }
            for waiter in waiters { waiter.continuation.resume(returning: .failure(.closed)) }
            if isDrained { continuation.resume() }
        }
    }

    /// Whether ``drain()`` has started.
    var isClosed: Bool {
        state.withLock { $0.closed }
    }
}
