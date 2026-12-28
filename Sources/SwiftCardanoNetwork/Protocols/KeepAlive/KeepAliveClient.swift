import NIOCore
import Logging
import Metrics

/// The single KeepAlive (protocol 8) client of an NtN connection.
///
/// Both the background probe loop and one-off `NodeToNodeConnection.keepAlive()`
/// calls go through this type. Probes run one at a time: a second caller
/// waits for the first to finish, because the protocol allows only one
/// outstanding `MsgKeepAlive`.
struct KeepAliveClient: Sendable {

    private let session: ProtocolSession<KeepAliveCodec>
    private let logger: Logger
    private let nextCookie = Locked(UInt16(0))

    init(channel: Channel, demux: DemuxHandler, logger: Logger = LoggerFactory.logger(subsystem: "keepalive")) {
        self.session = demux.session(
            protocolID: MuxSDU.ProtocolID.keepAlive, channel: channel,
            codec: KeepAliveCodec(), idle: KeepAliveState.idle,
            protocolName: "keepAlive", logger: logger)
        self.logger = logger
    }

    /// Send one `MsgKeepAlive` and wait for the matching response.
    ///
    /// The time limit covers sending the probe as well: a peer that stopped
    /// reading holds up the write. The wait for an earlier probe has the same
    /// limit. Time in which this side does not read does not count.
    ///
    /// - Parameter waitsForOwedReply: Wait for a response that an earlier probe
    ///   gave up on, instead of throwing `ProtocolError.replyPending`. The peer
    ///   has `timeoutSeconds` for that response as well.
    /// - Returns: The round-trip time.
    /// - Throws: `KeepAliveError.timeout` if no response arrives within
    ///   `timeoutSeconds`, `ProtocolError.replyPending` for a probe after that
    ///   while the response is still missing, or `KeepAliveError.cookieMismatch`
    ///   on a wrong echo, which also closes the connection.
    func probe(timeoutSeconds: Double, waitsForOwedReply: Bool = false) async throws -> Duration {
        let cookie = nextCookie.withLock { next in
            defer { next &+= 1 }
            return next
        }
        let timeout = KeepAliveError.timeout(
            cookie: cookie,
            elapsedNanoseconds: Int64(clamping: nanoseconds(fromSeconds: timeoutSeconds)))

        let rtt = try await session.exchange(
            timeout: (timeoutSeconds, timeout),
            turnTimeout: (timeoutSeconds, timeout),
            waitsForOwedReply: waitsForOwedReply
        ) { driver, _ in
            let clock = ContinuousClock()
            let start = clock.now
            try await driver.send(.keepAlive(cookie: cookie)) { state in
                guard let s = state as? KeepAliveState else { return state }
                return try s.afterSend(.keepAlive(cookie: cookie))
            }
            let response = try await driver.receive { msg, state in
                guard let s = state as? KeepAliveState else { return state }
                return try s.afterReceive(msg)
            }
            guard case .keepAliveResponse(let receivedCookie) = response else {
                throw ProtocolError.invalidTransition(
                    protocol: "keepAlive", state: "busy", message: String(describing: response)
                )
            }
            guard receivedCookie == cookie else {
                await driver.closeOnViolation()
                throw KeepAliveError.cookieMismatch(sent: cookie, received: receivedCookie)
            }
            return start.duration(to: clock.now)
        }

        logger.debug("KeepAlive: response received", metadata: [
            "cookie": "\(cookie)",
            "elapsedNs": "\(rtt.nanoseconds)"
        ])
        CardanoMetrics
            .timer(CardanoMetrics.keepAliveRTTSeconds)
            .recordNanoseconds(rtt.nanoseconds)
        return rtt
    }

    /// Send `MsgDone` if the protocol is idle. Best effort, used on close.
    func done() async {
        try? await session.exchange { driver, _ in
            try await driver.send(.done) { state in
                guard let s = state as? KeepAliveState else { return state }
                return try s.afterSend(.done)
            }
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
