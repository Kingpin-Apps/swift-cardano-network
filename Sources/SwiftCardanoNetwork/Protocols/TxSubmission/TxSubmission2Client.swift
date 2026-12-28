import Logging
import Metrics
import NIOCore

/// A provider of transactions that `TxSubmission2Client` calls when the remote
/// node requests IDs or bodies.
///
/// Implement this protocol to integrate your mempool. All methods are called
/// from within the TxSubmission2 serve loop.
public protocol TxSubmissionProvider: Sendable {
    /// Return up to `reqCount` transaction IDs that were not advertised before.
    ///
    /// `ackCount` says how many of the oldest advertised IDs the remote will not
    /// ask for again. It is never more than are outstanding.
    ///
    /// When `blocking` is `true` the implementation should suspend until at
    /// least one new transaction is available; returning an empty array ends
    /// the protocol. When `false` it must return immediately (returning an
    /// empty array is valid). `reqCount` can then be 0.
    func requestTxIds(
        blocking: Bool,
        ackCount: UInt16,
        reqCount: UInt16
    ) async throws -> [TxIdWithSize]

    /// Return the raw CBOR of the requested transactions.
    ///
    /// `ids` holds only IDs that were advertised and not acknowledged, each
    /// once. Return a buffer for every ID, in the same order.
    func requestTxs(_ ids: [TxId]) async throws -> [ByteBuffer]
}

/// Runs the TxSubmission2 mini-protocol (NtN only, protocol ID 4) in server-driven mode.
///
/// TxSubmission2 is **pull-based**: once `run(provider:)` has announced that this
/// side is ready, the remote node controls when it asks for transactions.
/// `TxSubmission2Client` drives the response loop, delegating mempool lookups to
/// a `TxSubmissionProvider`.
///
/// ## Usage
///
/// ```swift
/// struct MyMempool: TxSubmissionProvider {
///     func requestTxIds(blocking: Bool, ackCount: UInt16, reqCount: UInt16) async throws -> [TxIdWithSize] {
///         // return up to reqCount pending tx IDs from your mempool
///     }
///     func requestTxs(_ ids: [TxId]) async throws -> [ByteBuffer] {
///         // return the raw CBOR bodies for the requested IDs
///     }
/// }
///
/// let client = TxSubmission2Client(channel: channel, demux: demux)
/// try await client.run(provider: MyMempool())
/// ```
///
/// `run(provider:)` suspends until the provider ends the protocol or an error
/// is thrown. Cancel the enclosing `Task` to stop early. It can run once per
/// connection.
public struct TxSubmission2Client: Sendable {

    private let channel: Channel
    private let demux: DemuxHandler
    private let logger: Logger
    public init(
        channel: Channel,
        demux: DemuxHandler,
        logger: Logger = LoggerFactory.logger(subsystem: "txsubmission2")
    ) {
        self.channel = channel
        self.demux = demux
        self.logger = logger
    }

    // MARK: - Public API

    /// Start the TxSubmission2 serve loop, delegating to `provider` for mempool access.
    ///
    /// Returns when `provider` answers a blocking request with no IDs, which ends
    /// the protocol. Throws on protocol errors or if `provider` throws. A
    /// remote that asks for something the protocol does not allow is
    /// disconnected before `provider` is called.
    public func run(provider: some TxSubmissionProvider) async throws {
        let start = demux.companion(protocolID: MuxSDU.ProtocolID.txSubmission2) { Locked(false) }
        let isFirst = start.withLock { started in
            defer { started = true }
            return !started
        }
        guard isFirst else { throw TxSubmission2Error.alreadyStarted }

        let driver = makeDriver()
        var window = OutstandingTxIds()

        // The remote asks for nothing before it has read this.
        try await send(.initialize, driver)
        logger.debug("TxSubmission2: serve loop started")

        while true {
            let request = try await driver.receive { msg, state in
                guard let s = state as? TxSubmission2State else { return state }
                return try s.afterReceive(msg)
            }

            switch request {
            case .requestTxIds(let blocking, let ackCount, let reqCount):
                logger.debug(
                    "TxSubmission2: requestTxIds",
                    metadata: [
                        "blocking": "\(blocking)",
                        "ackCount": "\(ackCount)",
                        "reqCount": "\(reqCount)",
                    ])
                try await closingOnViolation(driver) {
                    try window.acknowledge(
                        Int(ackCount), requesting: Int(reqCount), blocking: blocking)
                }

                let entries = try await provider.requestTxIds(
                    blocking: blocking,
                    ackCount: ackCount,
                    reqCount: reqCount
                )
                guard entries.count <= Int(reqCount) else {
                    throw TxSubmission2Error.providerReturnedTooMany(
                        count: entries.count, limit: Int(reqCount))
                }
                if blocking, entries.isEmpty {
                    try await send(.done, driver)
                    logger.info("TxSubmission2: protocol done")
                    return
                }

                logger.debug("TxSubmission2: replyTxIds", metadata: ["count": "\(entries.count)"])
                try await send(.replyTxIds(entries), driver)
                window.append(entries.map(\.eraTxId))

                CardanoMetrics
                    .counter(
                        CardanoMetrics.txSubmissionsTotal,
                        dimensions: [("network", "ntn"), ("result", "advertised")]
                    )
                    .increment(by: entries.count)

            case .requestTxs(let ids):
                logger.debug("TxSubmission2: requestTxs", metadata: ["count": "\(ids.count)"])
                try await closingOnViolation(driver) { try window.check(requested: ids) }

                let bodies = try await provider.requestTxs(ids.map(\.id))
                guard bodies.count <= ids.count else {
                    throw TxSubmission2Error.providerReturnedTooMany(
                        count: bodies.count, limit: ids.count)
                }

                logger.debug("TxSubmission2: replyTxs", metadata: ["count": "\(bodies.count)"])
                let txs = zip(ids, bodies).map { EraTx(era: $0.era, rawCBOR: $1) }
                try await send(.replyTxs(txs), driver)

                CardanoMetrics
                    .counter(
                        CardanoMetrics.txSubmissionsTotal,
                        dimensions: [("network", "ntn"), ("result", "sent")]
                    )
                    .increment(by: txs.count)

            case .done:
                logger.info("TxSubmission2: protocol done")
                return

            default:
                throw ProtocolError.invalidTransition(
                    protocol: "txSubmission2",
                    state: "idle",
                    message: String(describing: request)
                )
            }
        }
    }

    // MARK: - Private

    private func send(
        _ message: TxSubmission2Message, _ driver: ProtocolDriver<TxSubmission2Codec>
    ) async throws {
        try await driver.send(message) { state in
            guard let s = state as? TxSubmission2State else { return state }
            return try s.afterSend(message)
        }
    }

    private func closingOnViolation(
        _ driver: ProtocolDriver<TxSubmission2Codec>, _ check: () throws -> Void
    ) async throws {
        do {
            try check()
        } catch {
            logger.error("TxSubmission2: invalid request", metadata: ["error": "\(error)"])
            await driver.closeOnViolation()
            throw error
        }
    }

    private func makeDriver() -> ProtocolDriver<TxSubmission2Codec> {
        ProtocolDriver(
            channel: channel,
            codec: TxSubmission2Codec(),
            protocolID: MuxSDU.ProtocolID.txSubmission2,
            initialState: TxSubmission2State.initial,
            // Nothing can have been missed: the remote waits for `initialize`.
            inboundStream: demux.register(protocolID: MuxSDU.ProtocolID.txSubmission2),
            protocolName: "txSubmission2",
            logger: logger,
            limits: .limits(protocolID: MuxSDU.ProtocolID.txSubmission2, config: demux.config)
        )
    }
}

// MARK: - OutstandingTxIds

/// The ids that were advertised and not acknowledged yet, oldest first.
///
/// The remote chooses the counts and ids of its requests, so they are checked
/// against this before the app sees them.
struct OutstandingTxIds {
    private(set) var ids: [EraTxId] = []

    /// Take a request for new ids into account.
    ///
    /// A blocking request is allowed only when nothing is left outstanding, and a
    /// non-blocking one only when something is, since the remote could otherwise
    /// wait for nothing or ask without end.
    mutating func acknowledge(_ count: Int, requesting requested: Int, blocking: Bool) throws {
        guard count <= ids.count else {
            throw TxSubmission2Error.acknowledgedTooMany(
                acknowledged: count, outstanding: ids.count)
        }
        guard requested > 0 || (!blocking && count > 0) else {
            throw TxSubmission2Error.requestedNothing
        }
        guard blocking == (count == ids.count) else {
            throw TxSubmission2Error.wrongRequestMode(blocking: blocking)
        }
        ids.removeFirst(count)
    }

    mutating func append(_ new: [EraTxId]) { ids += new }

    func check(requested: [EraTxId]) throws {
        var available = Set(ids)
        for id in requested where available.remove(id) == nil {
            throw TxSubmission2Error.requestedUnknownTx(id.id)
        }
    }
}
