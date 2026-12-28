import Dispatch
import Foundation
import NIOCore

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

/// A result that several parties may settle; the first one wins.
///
/// Lets a caller leave as soon as its task is cancelled or its time is up, while
/// the work it waited for goes on. A task group cannot do that: it always waits
/// for every child.
final class OneShot<Value: Sendable>: Sendable {
    private struct State {
        var result: Result<Value, any Error>?
        var continuation: CheckedContinuation<Value, any Error>?
    }

    private let state = Locked(State())

    /// Settle with `result`. Returns `false` if it was already settled.
    @discardableResult
    func settle(_ result: Result<Value, any Error>) -> Bool {
        let (first, waiting) = state.withLock { state -> (Bool, CheckedContinuation<Value, any Error>?) in
            guard state.result == nil else { return (false, nil) }
            state.result = result
            defer { state.continuation = nil }
            return (true, state.continuation)
        }
        waiting?.resume(with: result)
        return first
    }

    /// Wait for the result. May be called once.
    ///
    /// - Parameter onCancel: Runs when the waiting task is cancelled, just
    ///   before the result is settled with `CancellationError`.
    func value(onCancel: @escaping @Sendable () -> Void = {}) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let settled = state.withLock { state -> Result<Value, any Error>? in
                    if state.result == nil { state.continuation = continuation }
                    return state.result
                }
                if let settled { continuation.resume(with: settled) }
            }
        } onCancel: {
            onCancel()
            settle(.failure(CancellationError()))
        }
    }
}

/// Run `work`, but return after `seconds` at the latest. The work is cancelled
/// then, and not waited for.
func runWithin(seconds: Double, _ work: @escaping @Sendable () async -> Void) async {
    let finished = OneShot<Void>()
    let task = Task {
        await work()
        finished.settle(.success(()))
    }
    let timer = Task {
        try await Task.sleep(nanoseconds: nanoseconds(fromSeconds: seconds))
        finished.settle(.success(()))
    }
    try? await finished.value()
    task.cancel()
    timer.cancel()
}

/// Convert seconds to nanoseconds without trapping on values that a
/// configuration may hold: negative and NaN give 0, very large ones 10 years.
func nanoseconds(fromSeconds seconds: Double) -> UInt64 {
    let tenYears = 315_360_000.0
    guard seconds > 0 else { return 0 }
    return UInt64(min(seconds, tenYears) * 1_000_000_000)
}

extension TimeAmount {
    static func fromSeconds(_ seconds: Double) -> TimeAmount {
        .nanoseconds(Int64(clamping: SwiftCardanoNetwork.nanoseconds(fromSeconds: seconds)))
    }
}
