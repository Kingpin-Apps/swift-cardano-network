import NIOCore
import Logging
import Metrics
import Dispatch

/// Runs the BlockFetch mini-protocol (NtN only, protocol ID 3) and downloads
/// complete block bodies for a requested range of points.
///
/// ## Usage
///
/// ```swift
/// let client = BlockFetchClient(channel: channel, demux: demux)
///
/// let blocks = try await client.fetch(
///     from: .blockPoint(slot: 1_000_000, hash: startHash),
///     to:   .blockPoint(slot: 1_001_000, hash: endHash)
/// )
///
/// for block in blocks {
///     print("Block body: \(block.readableBytes) bytes")
/// }
/// ```
///
/// All clients of one connection share the protocol's state, and requests run one
/// at a time in the order of the calls. When a call is cancelled, the rest of its
/// batch is read and thrown away. Until it has ended, further calls throw
/// `ProtocolError.replyPending`.
///
/// The result is held in memory. `ProtocolConfig.fetchLimits` limits it, and a
/// peer that sends more is disconnected.
///
/// - Note: BlockFetch is NtN-only. For NtC connections use ChainSync with
///   `mode: .nodeToClient`, which delivers full blocks directly.
public struct BlockFetchClient: Sendable {

    private let channel: Channel
    private let demux: DemuxHandler
    private let logger: Logger

    public init(
        channel: Channel,
        demux: DemuxHandler,
        logger: Logger = LoggerFactory.logger(subsystem: "blockfetch")
    ) {
        self.channel = channel
        self.demux = demux
        self.logger = logger
    }

    // MARK: - Public API

    /// Download all block bodies in the range `[from, to]`, both ends included.
    ///
    /// The buffers are the peer's answer as it came. Only their number and size
    /// are checked, not that they are the blocks of the range. Use the
    /// overload that returns `[EraBlock]` to have that checked, or compare the
    /// slots, hashes and body hashes yourself.
    ///
    /// - Returns: An array of raw CBOR `ByteBuffer`s, one per block, in the
    ///   order in which the peer sent them.
    /// - Throws: `BlockFetchError.emptyBatch` if the peer sends no blocks,
    ///   `BlockFetchError.tooManyBlocks` or `.batchTooLarge` if it sends more
    ///   than allowed, or a `ProtocolError` on protocol violations.
    public func fetch(from startPoint: Point, to endPoint: Point) async throws -> [ByteBuffer] {
        let limits = demux.config.fetchLimits
        return try await session().exchange { [logger] driver, caller in
            try await Self.fetch(
                from: startPoint, to: endPoint, limits: limits,
                driver: driver, caller: caller, logger: logger)
        }
    }

    // MARK: - Private

    private static func fetch(
        from startPoint: Point,
        to endPoint: Point,
        limits: FetchLimits,
        driver: ProtocolDriver<BlockFetchCodec>,
        caller: ProtocolSession<BlockFetchCodec>.Caller,
        logger: Logger
    ) async throws -> [ByteBuffer] {
        let start  = DispatchTime.now()
        let maxBlocks = min(limits.maxBlocks, blockCountBound(from: startPoint, to: endPoint))

        logger.debug("BlockFetch: requesting range", metadata: [
            "from": "\(startPoint)",
            "to":   "\(endPoint)"
        ])

        try await driver.send(.requestRange(from: startPoint, to: endPoint)) { state in
            guard let s = state as? BlockFetchState else { return state }
            return try s.afterSend(.requestRange(from: startPoint, to: endPoint))
        }

        // First server response: startBatch or noBlocks.
        let first = try await driver.receive { msg, state in
            guard let s = state as? BlockFetchState else { return state }
            return try s.afterReceive(msg)
        }

        switch first {
        case .noBlocks:
            logger.warning("BlockFetch: no blocks in range", metadata: [
                "from": "\(startPoint)",
                "to":   "\(endPoint)"
            ])
            throw BlockFetchError.emptyBatch

        case .startBatch:
            logger.debug("BlockFetch: batch started")

        default:
            throw ProtocolError.invalidTransition(
                protocol: "blockFetch",
                state: "busy",
                message: String(describing: first)
            )
        }

        // Collect block bodies until batchDone.
        var blocks: [ByteBuffer] = []
        var blockCount = 0
        var byteCount = 0

        while true {
            let msg = try await driver.receive { msg, state in
                guard let s = state as? BlockFetchState else { return state }
                return try s.afterReceive(msg)
            }

            switch msg {
            case .block(let body):
                blockCount += 1
                byteCount += body.readableBytes
                guard blockCount <= maxBlocks else {
                    await driver.closeOnViolation()
                    throw BlockFetchError.tooManyBlocks(limit: maxBlocks)
                }
                guard byteCount <= limits.maxBytes else {
                    await driver.closeOnViolation()
                    throw BlockFetchError.batchTooLarge(limit: limits.maxBytes)
                }
                // Nobody will look at the blocks of a cancelled call.
                if caller.hasLeft { blocks = [] } else { blocks.append(body) }

            case .batchDone:
                guard blockCount > 0 else {
                    logger.warning("BlockFetch: batch without blocks")
                    throw BlockFetchError.emptyBatch
                }
                logger.info("BlockFetch: batch complete", metadata: [
                    "blockCount": "\(blockCount)",
                    "from": "\(startPoint)",
                    "to":   "\(endPoint)"
                ])
                CardanoMetrics
                    .counter(CardanoMetrics.blocksReceivedTotal, dimensions: [("network", "ntn")])
                    .increment(by: blockCount)
                CardanoMetrics
                    .timer(CardanoMetrics.blockFetchDurationSeconds)
                    .recordNanoseconds(DispatchTime.nanosecondsSince(start))
                return blocks

            default:
                throw ProtocolError.invalidTransition(
                    protocol: "blockFetch",
                    state: "streaming",
                    message: String(describing: msg)
                )
            }
        }
    }

    /// The most blocks that the range `[start, end]` can hold.
    ///
    /// A slot holds one block, and at an epoch start in the Byron era an epoch
    /// boundary block as well.
    static func blockCountBound(from start: Point, to end: Point) -> Int {
        if start == end { return 1 }
        func slot(_ point: Point) -> UInt64 {
            if case .blockPoint(let slot, _) = point { return slot }
            return 0
        }
        guard slot(end) >= slot(start) else { return 0 }
        let distance = slot(end) - slot(start)
        let byronEpochSlots: UInt64 = 21_600
        let bound = distance.addingReportingOverflow(distance / byronEpochSlots + 3)
        return bound.overflow ? .max : Int(clamping: bound.partialValue)
    }

    private func session() -> ProtocolSession<BlockFetchCodec> {
        demux.session(
            protocolID: MuxSDU.ProtocolID.blockFetch, channel: channel,
            codec: BlockFetchCodec(), idle: BlockFetchState.idle,
            protocolName: "blockFetch", logger: logger)
    }
}
