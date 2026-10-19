import NIOCore
import Logging
import Metrics
import Dispatch

/// The single KeepAlive (protocol 8) client of an NtN connection.
///
/// Both the background probe loop and one-off `NodeToNodeConnection.keepAlive()`
/// calls go through this actor. Probes run one at a time: a second caller
/// waits for the first to finish, because the protocol allows only one
/// outstanding `MsgKeepAlive`.
actor KeepAliveClient {

    private let driver: ProtocolDriver<KeepAliveCodec>
    private let logger: Logger
    private var cookie: UInt16 = 0

    /// Set once a probe has failed. The protocol state is then unknown, so
    /// later probes fail fast instead of tripping an agency violation.
    private var failure: (any Error)?

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(channel: Channel, demux: DemuxHandler, logger: Logger = LoggerFactory.logger(subsystem: "keepalive")) {
        let stream = demux.register(protocolID: MuxSDU.ProtocolID.keepAlive)
        self.driver = ProtocolDriver(
            channel: channel,
            codec: KeepAliveCodec(),
            protocolID: MuxSDU.ProtocolID.keepAlive,
            initialState: KeepAliveState.idle,
            inboundStream: stream,
            protocolName: "keepAlive",
            logger: logger
        )
        self.logger = logger
    }

    /// Send one `MsgKeepAlive` and wait for the matching response.
    ///
    /// - Returns: The round-trip time.
    /// - Throws: `KeepAliveError.timeout` if no response arrives within
    ///   `timeoutSeconds`, `KeepAliveError.cookieMismatch` on a wrong echo, or
    ///   the earlier failure if a previous probe already failed.
    func probe(timeoutSeconds: Double) async throws -> Duration {
        await acquire()
        defer { release() }
        if let failure { throw failure }

        let sentCookie = cookie
        cookie &+= 1
        let clock = ContinuousClock()
        let start = clock.now
        let driver = self.driver

        do {
            try await driver.send(.keepAlive(cookie: sentCookie)) { state in
                guard let s = state as? KeepAliveState else { return state }
                return try s.afterSend(.keepAlive(cookie: sentCookie))
            }

            let response = try await withThrowingTaskGroup(of: KeepAliveMessage.self) { group in
                group.addTask {
                    try await driver.receive { msg, state in
                        guard let s = state as? KeepAliveState else { return state }
                        return try s.afterReceive(msg)
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    let elapsed = start.duration(to: clock.now)
                    throw KeepAliveError.timeout(cookie: sentCookie, elapsedNanoseconds: elapsed.nanoseconds)
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }

            guard case .keepAliveResponse(let receivedCookie) = response else {
                throw ProtocolError.invalidTransition(
                    protocol: "keepAlive", state: "busy", message: String(describing: response)
                )
            }
            guard receivedCookie == sentCookie else {
                throw KeepAliveError.cookieMismatch(sent: sentCookie, received: receivedCookie)
            }
        } catch {
            if !(error is CancellationError) { failure = error }
            throw error
        }

        let rtt = start.duration(to: clock.now)
        logger.debug("KeepAlive: response received", metadata: [
            "cookie": "\(sentCookie)",
            "elapsedNs": "\(rtt.nanoseconds)"
        ])
        CardanoMetrics
            .timer(CardanoMetrics.keepAliveRTTSeconds)
            .recordNanoseconds(rtt.nanoseconds)
        return rtt
    }

    /// Send `MsgDone` if the protocol is idle. Best effort, used on close.
    func done() async {
        await acquire()
        defer { release() }
        guard failure == nil else { return }
        try? await driver.send(.done) { state in
            guard let s = state as? KeepAliveState else { return state }
            return try s.afterSend(.done)
        }
    }

    // MARK: - One probe at a time

    private func acquire() async {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

extension Duration {
    /// The duration in whole nanoseconds, saturating at `Int64.max`.
    var nanoseconds: Int64 {
        let (seconds, attoseconds) = components
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !overflow else { return .max }
        return whole + attoseconds / 1_000_000_000
    }
}
