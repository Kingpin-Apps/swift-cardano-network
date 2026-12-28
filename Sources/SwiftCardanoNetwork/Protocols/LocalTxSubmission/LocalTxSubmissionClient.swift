import NIOCore
import Logging
import Metrics

/// Runs the LocalTxSubmission mini-protocol (NtC, protocol ID 6) and exposes a
/// single `submit(_:)` call.
///
/// ## Usage
///
/// ```swift
/// let client = LocalTxSubmissionClient(channel: channel, demux: demux)
///
/// // Build your transaction with swift-cardano-core, then submit:
/// let tx = RawTransaction(era: .conway, rawCBOR: signedTxCBOR)
/// do {
///     try await client.submit(tx)
///     print("Transaction accepted")
/// } catch LocalTxSubmissionError.rejected(let rejection) {
///     print("Rejected era=\(rejection.era) reason=\(rejection.reasonCBOR.readableBytes) bytes")
/// }
/// ```
///
/// All clients of one connection share the protocol's state, and submissions run
/// one at a time in the order of the calls: the node answers in order, and its
/// verdicts do not say which transaction they are about.
public struct LocalTxSubmissionClient: Sendable {

    private let channel: Channel
    private let demux: DemuxHandler
    private let logger: Logger

    public init(
        channel: Channel,
        demux: DemuxHandler,
        logger: Logger = LoggerFactory.logger(subsystem: "localtxsubmission")
    ) {
        self.channel = channel
        self.demux = demux
        self.logger = logger
    }

    // MARK: - Public API

    /// Submit a pre-CBOR-encoded era-tagged transaction to the node.
    ///
    /// Returns normally when the node accepts the transaction.
    ///
    /// Cancelling the call does not take the transaction back: the node may
    /// have it already, and may still accept it. Until the node has answered,
    /// further calls throw `ProtocolError.replyPending`.
    ///
    /// - Throws: `LocalTxSubmissionError.rejected(_:)` if the node rejected the
    ///   transaction, or a `ProtocolError` on protocol violations.
    public func submit(_ tx: RawTransaction) async throws {
        try await session().exchange { [logger] driver, _ in
            try await Self.submit(tx, driver: driver, logger: logger)
        }
    }

    // MARK: - Private

    private static func submit(
        _ tx: RawTransaction, driver: ProtocolDriver<LocalTxSubmissionCodec>, logger: Logger
    ) async throws {
        logger.debug("LocalTxSubmission: submitting tx", metadata: [
            "era":   "\(tx.era)",
            "bytes": "\(tx.rawCBOR.readableBytes)"
        ])

        try await driver.send(.submitTx(tx)) { state in
            guard let s = state as? LocalTxSubmissionState else { return state }
            return try s.afterSend(.submitTx(tx))
        }

        let response = try await driver.receive { msg, state in
            guard let s = state as? LocalTxSubmissionState else { return state }
            return try s.afterReceive(msg)
        }

        switch response {
        case .acceptTx:
            logger.info("LocalTxSubmission: tx accepted", metadata: ["era": "\(tx.era)"])
            CardanoMetrics
                .counter(CardanoMetrics.txSubmissionsTotal,
                         dimensions: [("network", "ntc"), ("result", "accepted")])
                .increment()

        case .rejectTx(let rejection):
            logger.warning("LocalTxSubmission: tx rejected", metadata: [
                "era":         "\(rejection.era)",
                "reasonBytes": "\(rejection.reasonCBOR.readableBytes)"
            ])
            CardanoMetrics
                .counter(CardanoMetrics.txSubmissionsTotal,
                         dimensions: [("network", "ntc"), ("result", "rejected")])
                .increment()
            throw LocalTxSubmissionError.rejected(rejection)

        default:
            throw ProtocolError.invalidTransition(
                protocol: "localTxSubmission",
                state: "busy",
                message: String(describing: response)
            )
        }
    }

    private func session() -> ProtocolSession<LocalTxSubmissionCodec> {
        demux.session(
            protocolID: MuxSDU.ProtocolID.localTxSubmission, channel: channel,
            codec: LocalTxSubmissionCodec(), idle: LocalTxSubmissionState.idle,
            protocolName: "localTxSubmission", logger: logger)
    }
}
