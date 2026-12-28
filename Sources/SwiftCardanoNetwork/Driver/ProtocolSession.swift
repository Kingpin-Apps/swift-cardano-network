import Logging
import NIOCore

/// The state of one request/response mini-protocol on one connection.
///
/// Replies carry no id: the remote answers in order. So there is one driver
/// for the whole connection, and its exchanges run one at a time.
///
/// An exchange always runs to its end, even when its caller is cancelled or
/// its time is up. The caller gets the error at once, and the reply that is
/// still owed is read and thrown away in the background. Until then, new calls
/// throw `ProtocolError.replyPending`. An exchange that fails before the
/// protocol is back in its idle state makes the protocol unusable, and
/// later calls throw `ProtocolError.protocolFailed`.
actor ProtocolSession<Codec: ProtocolCodec> {

    /// Tells an exchange that nobody waits for its result any more.
    final class Caller: Sendable {
        private let left = Locked(false)
        /// The exchange should end as soon as the protocol allows.
        var hasLeft: Bool { left.withLock { $0 } }
        fileprivate func leave() { left.withLock { $0 = true } }
    }

    private let driver: ProtocolDriver<Codec>
    private let protocolName: String
    private let isIdle: @Sendable (any ProtocolState) -> Bool
    private let hasQueuedData: @Sendable () -> Bool

    /// The exchange that is running, if any.
    private var current: Caller?
    private var failure: (any Error)?

    private var isTaken = false
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextWaiterID: UInt64 = 0

    init(
        driver: ProtocolDriver<Codec>,
        protocolName: String,
        isIdle: @escaping @Sendable (any ProtocolState) -> Bool,
        hasQueuedData: @escaping @Sendable () -> Bool = { false }
    ) {
        self.driver = driver
        self.protocolName = protocolName
        self.isIdle = isIdle
        self.hasQueuedData = hasQueuedData
    }

    /// Run one exchange, after those that were started before it.
    ///
    /// - Parameters:
    ///   - timeout: How long the caller waits for `body`, and the error it
    ///     gets then. The wait for earlier exchanges does not count.
    ///   - waitsForOwedReply: Wait for the reply that an abandoned exchange
    ///     still owes, instead of throwing `ProtocolError.replyPending`.
    ///   - unclaimed: Gets the output if the caller left before it was ready.
    ///     Runs before the next exchange starts.
    ///   - body: The exchange. It must leave the protocol idle, also when it
    ///     throws an ordinary result such as a rejection.
    func exchange<Output: Sendable>(
        timeout: (seconds: Double, error: any Error)? = nil,
        waitsForOwedReply: Bool = false,
        unclaimed: (@Sendable (Output) -> Void)? = nil,
        _ body: @escaping @Sendable (ProtocolDriver<Codec>, Caller) async throws -> Output
    ) async throws -> Output {
        try Task.checkCancellation()
        if !waitsForOwedReply, current?.hasLeft == true {
            throw ProtocolError.replyPending(protocol: protocolName)
        }
        try await takeTurn()
        do {
            try await checkUsable()
        } catch {
            giveTurn()
            throw error
        }

        let caller = Caller()
        current = caller
        let result = OneShot<Output>()

        Task {
            let outcome: Result<Output, any Error>
            do {
                outcome = .success(try await body(driver, caller))
            } catch {
                outcome = .failure(error)
            }
            // A caller who goes on at once waits its turn until `end`.
            if !result.settle(outcome), let unclaimed, case .success(let output) = outcome {
                unclaimed(output)
            }
            await self.end(outcome)
        }

        let timer = timeout.map { timeout in
            Task {
                try await Task.sleep(nanoseconds: nanoseconds(fromSeconds: timeout.seconds))
                caller.leave()
                result.settle(.failure(timeout.error))
            }
        }
        defer { timer?.cancel() }

        return try await result.value(onCancel: { caller.leave() })
    }

    // MARK: - State

    private func checkUsable() async throws {
        try Task.checkCancellation()
        if let failure {
            if case ProtocolError.connectionClosed = failure { throw failure }
            throw ProtocolError.protocolFailed(
                protocol: protocolName, reason: String(describing: failure))
        }
        // The remote may speak only when asked. Data that is here already
        // would be taken for the reply to the next request.
        let hasUnreadBytes = await driver.hasUnreadBytes
        if hasUnreadBytes || hasQueuedData() {
            let error = ProtocolError.invalidTransition(
                protocol: protocolName, state: "idle", message: "unsolicited data")
            failure = error
            await driver.closeOnViolation()
            throw error
        }
    }

    private func end<Output>(_ outcome: Result<Output, any Error>) async {
        let state = await driver.state
        if !isIdle(state), failure == nil {
            if case .failure(let error) = outcome {
                failure = error
            } else {
                failure = ProtocolError.unexpectedReceive(
                    protocol: protocolName, state: String(describing: state))
            }
        }
        current = nil
        giveTurn()
    }

    // MARK: - One at a time

    private func takeTurn() async throws {
        guard isTaken else {
            isTaken = true
            return
        }
        let id = nextWaiterID
        nextWaiterID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.stopWaiting(id) }
        }
    }

    private func giveTurn() {
        if waiters.isEmpty {
            isTaken = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func stopWaiting(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
