import NIOCore
import Logging
import Metrics

/// Runs the ChainSync mini-protocol and exposes chain events as an
/// `AsyncThrowingStream`.
///
/// ## Typical NtC usage
///
/// ```swift
/// let client = ChainSyncClient(channel: channel, demux: demux, config: config, mode: .nodeToClient)
///
/// // Stream from a known point (or origin)
/// for try await event in client.follow(from: [.blockPoint(slot: 1_000_000, hash: knownHash)]) {
///     switch event {
///     case .rollForward(let block, let tip):
///         print("New block era=\(block.era) tip=\(tip.blockNo)")
///     case .rollBackward(let point, _):
///         print("Rollback to \(point)")
///     }
/// }
/// ```
///
/// ## Intersection finding
///
/// When `points` is non-empty the client first sends `FindIntersect` and waits
/// for `IntersectFound` (or `IntersectNotFound`, which throws
/// `ChainSyncError.intersectionNotFound`). Pass an empty array to start from
/// where the node's read pointer is: the origin on a new connection, or after the
/// last event of an earlier `follow` on the same connection.
///
/// ## Demand
///
/// The next event is requested when the loop asks for it, and not before, so a
/// slow loop never lets events pile up. The client does not check that headers
/// link to each other or that a rollback goes to a known point.
public struct ChainSyncClient: Sendable {

    public enum Mode: Sendable { case nodeToNode, nodeToClient }

    private let channel: Channel
    private let demux: DemuxHandler
    private let protocolID: UInt16
    private let logger: Logger

    public init(
        channel: Channel,
        demux: DemuxHandler,
        protocolID: UInt16 = MuxSDU.ProtocolID.chainSync,
        logger: Logger = LoggerFactory.logger(subsystem: "chainsync")
    ) {
        self.channel = channel
        self.demux = demux
        self.protocolID = protocolID
        self.logger = logger
    }

    // MARK: - Public API

    /// Begin streaming chain events from the first intersection in `points`.
    ///
    /// Nothing is sent before the first event is read. Cancelling the reading
    /// `Task` (or breaking out of the `for try await` loop) ends the stream. An
    /// event that arrives after a cancellation is kept for the next `follow`
    /// without `points` on this connection.
    ///
    /// One stream at a time uses the connection: when a newer one is read for
    /// the first time, the older one throws `ChainSyncError.followReplaced`.
    ///
    /// The stream throws `ChainSyncError.unexpectedIntersection` if the peer
    /// answers with a point that is not in `points`.
    public func follow(from points: [Point] = []) -> AsyncThrowingStream<ChainEvent, Error> {
        let follower = makeFollower(from: points)
        return AsyncThrowingStream(unfolding: { try await follower.next() })
    }

    /// The source of events behind `follow(from:)`.
    func makeFollower(from points: [Point]) -> ChainFollower {
        ChainFollower(
            points: points,
            session: demux.session(
                protocolID: protocolID, channel: channel, codec: ChainSyncCodec(),
                idle: ChainSyncState.idle, protocolName: "chainSync", logger: logger),
            position: demux.companion(protocolID: protocolID) { ChainFollower.Position() },
            logger: logger)
    }
}

// MARK: - ChainFollower

/// Reads chain events one by one, each time it is asked for one.
final class ChainFollower: Sendable {

    /// What the followers of one connection share.
    final class Position: Sendable {
        struct State {
            /// Counts the followers that took over; the last one may read.
            var follower = 0
            /// An event that was requested by a reader who left before it came.
            var unread: ChainEvent?
        }
        let state = Locked(State())
    }

    private struct Progress {
        /// This follower's number, once it has started.
        var number: Int?
        var hasEnded = false
    }

    private let points: [Point]
    private let session: ProtocolSession<ChainSyncCodec>
    private let position: Position
    private let logger: Logger
    private let progress = Locked(Progress())

    init(
        points: [Point], session: ProtocolSession<ChainSyncCodec>, position: Position, logger: Logger
    ) {
        self.points = points
        self.session = session
        self.position = position
        self.logger = logger
    }

    /// Wait for the next event and convert it. An event that cannot be converted
    /// ends the follower.
    func next<Event>(_ convert: (ChainEvent) throws -> Event) async throws -> Event? {
        guard let event = try await next() else { return nil }
        do {
            return try convert(event)
        } catch {
            progress.withLock { $0.hasEnded = true }
            throw error
        }
    }

    /// Wait for the next event. Returns `nil` once the task is cancelled, or
    /// after an error was thrown.
    func next() async throws -> ChainEvent? {
        let (number, isFirst) = progress.withLock { progress -> (Int?, Bool) in
            if progress.hasEnded { return (nil, false) }
            if let number = progress.number { return (number, false) }
            let number = position.state.withLock { state in
                state.follower += 1
                return state.follower
            }
            progress.number = number
            return (number, true)
        }
        guard let number else { return nil }

        do {
            return try await session.exchange(
                waitsForOwedReply: true,
                unclaimed: { [position] event in position.state.withLock { $0.unread = event } }
            ) { [points, position, logger] driver, _ in
                guard position.state.withLock({ $0.follower == number }) else {
                    throw ChainSyncError.followReplaced
                }
                if isFirst, !points.isEmpty {
                    try await findIntersection(points, driver: driver, logger: logger)
                    position.state.withLock { $0.unread = nil }
                }
                let unread = position.state.withLock { state in
                    defer { state.unread = nil }
                    return state.unread
                }
                if let unread { return unread }
                return try await requestNextEvent(driver: driver, logger: logger)
            }
        } catch {
            progress.withLock { $0.hasEnded = true }
            if error is CancellationError { return nil }
            throw error
        }
    }
}

// MARK: - Intersection

private func findIntersection(
    _ points: [Point],
    driver: ProtocolDriver<ChainSyncCodec>,
    logger: Logger
) async throws {
    try await driver.send(.findIntersect(points)) { state in
        guard let s = state as? ChainSyncState else { return state }
        return try s.afterSend(.findIntersect(points))
    }

    let response = try await driver.receive { msg, state in
        guard let s = state as? ChainSyncState else { return state }
        return try s.afterReceive(msg)
    }

    switch response {
    case .intersectFound(let pt, let tip):
        guard points.contains(pt) else {
            await driver.closeOnViolation()
            throw ChainSyncError.unexpectedIntersection(pt)
        }
        logger.info("ChainSync intersection found", metadata: [
            "slot": "\(slotOf(pt))",
            "hash": "\(hashOf(pt))",
            "tipBlockNo": "\(tip.blockNo)"
        ])
    case .intersectNotFound(let tip):
        logger.warning("ChainSync intersection not found", metadata: [
            "requestedPoints": "\(points.count)",
            "tipBlockNo": "\(tip.blockNo)"
        ])
        throw ChainSyncError.intersectionNotFound(tip)
    default:
        throw ProtocolError.invalidTransition(
            protocol: "chainSync", state: "intersect",
            message: String(describing: response)
        )
    }
}

// MARK: - RequestNext / event extraction

/// Send `RequestNext`, then consume server responses until a `RollForward` or
/// `RollBackward` is available (transparently handling `AwaitReply`).
private func requestNextEvent(
    driver: ProtocolDriver<ChainSyncCodec>,
    logger: Logger
) async throws -> ChainEvent {

    try await driver.send(.requestNext) { state in
        guard let s = state as? ChainSyncState else { return state }
        return try s.afterSend(.requestNext)
    }

    return try await receiveChainEvent(driver: driver, logger: logger)
}

/// Receive a `RollForward` or `RollBackward`, transparently passing through
/// any `AwaitReply` (which just means the server will reply *later* — we wait).
private func receiveChainEvent(
    driver: ProtocolDriver<ChainSyncCodec>,
    logger: Logger
) async throws -> ChainEvent {

    let message = try await driver.receive { msg, state in
        guard let s = state as? ChainSyncState else { return state }
        return try s.afterReceive(msg)
    }

    switch message {
    case .rollForward(let block, let tip):
        logger.debug("ChainSync new tip", metadata: [
            "era": "\(block.era)",
            "tipBlockNo": "\(tip.blockNo)",
            "tipSlot": "\(slotOf(tip.point))"
        ])
        emitForwardMetrics(tip: tip)
        return .rollForward(block: block, tip: tip)

    case .rollBackward(let point, let tip):
        logger.warning("ChainSync rollback", metadata: [
            "toSlot": "\(slotOf(point))",
            "toHash": "\(hashOf(point))",
            "tipBlockNo": "\(tip.blockNo)"
        ])
        CardanoMetrics
            .counter(CardanoMetrics.rollbacksTotal, dimensions: [("network", "ntc")])
            .increment()
        return .rollBackward(to: point, tip: tip)

    case .awaitReply:
        // Server has no new data yet but will send an unsolicited reply when it does.
        // Just wait for the follow-up without sending another RequestNext. The
        // state machine allows only one `AwaitReply` per request.
        return try await receiveChainEvent(driver: driver, logger: logger)

    default:
        throw ProtocolError.invalidTransition(
            protocol: "chainSync",
            state: "canAwait/mustReply",
            message: String(describing: message)
        )
    }
}

// MARK: - Metrics

private func emitForwardMetrics(tip: Tip) {
    CardanoMetrics
        .counter(CardanoMetrics.blocksReceivedTotal, dimensions: [("network", "ntc")])
        .increment()
    CardanoMetrics
        .gauge(CardanoMetrics.chainTipSlot, dimensions: [("network", "ntc")])
        .record(Double(slotOf(tip.point)))
    CardanoMetrics
        .gauge(CardanoMetrics.chainTipBlock, dimensions: [("network", "ntc")])
        .record(Double(tip.blockNo))
}

// MARK: - Point helpers

private func slotOf(_ point: Point) -> UInt64 {
    switch point {
    case .origin:              return 0
    case .blockPoint(let s, _): return s
    }
}

private func hashOf(_ point: Point) -> String {
    switch point {
    case .origin:              return "origin"
    case .blockPoint(_, let h): return h.prefix(4).map { String(format: "%02x", $0) }.joined() + "…"
    }
}
