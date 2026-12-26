// Waiting with a limit: for an operation, or for a result settled elsewhere.

import NIOConcurrencyHelpers

/// An operation that took longer than its limit.
struct TimedOut: Error, CustomStringConvertible {
    var limit: Duration
    var description: String { "no answer within \(limit)" }
}

/// `operation`, or ``TimedOut`` when it takes longer than `limit` (the
/// operation is then cancelled).
func within<T: Sendable>(_ limit: Duration?, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    guard let limit else { return try await operation() }
    return try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: limit)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next(), let value = first else { throw TimedOut(limit: limit) }
        return value
    }
}

/// A result that comes later, waited for with or without a limit: unlike
/// a task's `value`, a wait that runs out returns at once.
final class Settled<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, any Error>?
        var next = 0
        var waiters: [Int: CheckedContinuation<Result<T, any Error>?, Never>] = [:]
    }

    private let state = NIOLockedValueBox(State())

    init() {}

    /// Sets the result once and wakes every waiter.
    func set(_ result: Result<T, any Error>) {
        let waiters = state.withLockedValue { state -> [CheckedContinuation<Result<T, any Error>?, Never>] in
            guard state.result == nil else { return [] }
            state.result = result
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: result) }
    }

    /// The result.
    func wait() async -> Result<T, any Error> {
        // Without a limit the wait only ends with the result.
        await wait(upTo: nil)!
    }

    /// The result, or `nil` when it has not come within `limit`.
    func wait(upTo limit: Duration?) async -> Result<T, any Error>? {
        await withCheckedContinuation { continuation in
            let (ready, id) = state.withLockedValue { state -> (Result<T, any Error>?, Int) in
                if let result = state.result { return (result, -1) }
                let id = state.next
                state.next += 1
                state.waiters[id] = continuation
                return (nil, id)
            }
            if let ready {
                continuation.resume(returning: ready)
                return
            }
            guard let limit else { return }
            Task {
                try? await Task.sleep(for: limit)
                let expired = self.state.withLockedValue { $0.waiters.removeValue(forKey: id) }
                expired?.resume(returning: nil)
            }
        }
    }
}
