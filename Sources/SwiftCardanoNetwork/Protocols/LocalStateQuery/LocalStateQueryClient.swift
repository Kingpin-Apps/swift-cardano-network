import NIOCore
import Logging
import Metrics
import Dispatch

/// Runs the LocalStateQuery mini-protocol (NtC, protocol ID 7) and exposes
/// a single `query(_:at:)` call.
///
/// ## Usage
///
/// ```swift
/// let client = LocalStateQueryClient(channel: channel, demux: demux)
///
/// // Query at the node's current volatile tip (most common)
/// var qBuf = allocator.buffer(capacity: rawCBOR.count)
/// qBuf.writeBytes(rawCBOR)
/// let result = try await client.query(.raw(RawQuery(era: 6, rawCBOR: qBuf)))
///
/// // Query at a specific immutable chain point
/// let result = try await client.query(
///     .raw(RawQuery(era: 6, rawCBOR: qBuf)),
///     at: .specific(.blockPoint(slot: 1_000_000, hash: hash))
/// )
/// ```
///
/// Each call acquires a snapshot → runs the query → releases the snapshot in a
/// single session. All clients of one connection share the protocol's state, and
/// calls run one at a time in the order in which they are made.
///
/// A cancelled call returns at once. The node's answer is still read, and the
/// snapshot released, in the background. Until then, further calls throw
/// `ProtocolError.replyPending`.
///
/// Query duration is recorded as `cardano_network_query_duration_seconds`.
public struct LocalStateQueryClient: Sendable {

    private let channel: Channel
    private let demux: DemuxHandler
    private let logger: Logger

    /// The negotiated NtC wire version this client is operating against.
    ///
    /// Set by `NodeToClientConnection` after Handshake completes.  Query
    /// factories in `LedgerQuery+Typed.swift` consult this (via `NtcQueryGate`)
    /// to choose the correct CBOR tag for queries whose wire encoding changed
    /// across NtC versions and to refuse early when a caller asks for a query
    /// the negotiated version cannot service.  Defaults to `0` for direct
    /// callers and tests that don't go through `NodeToClientConnection`.
    public let negotiatedVersion: UInt16

    public init(
        channel: Channel,
        demux: DemuxHandler,
        negotiatedVersion: UInt16 = 0,
        logger: Logger = LoggerFactory.logger(subsystem: "localstatequery")
    ) {
        self.channel = channel
        self.demux = demux
        self.negotiatedVersion = negotiatedVersion
        self.logger = logger
    }

    // MARK: - Public API

    /// Query the ledger at the node's current volatile tip.
    ///
    /// - Parameter query: The pre-encoded era-tagged ledger query.
    /// - Returns: The era-tagged result from the node.
    /// - Throws: `LocalStateQueryError.acquireFailed` if the node cannot serve
    ///   the volatile tip, or a `ProtocolError` on protocol violations.
    public func query(_ query: LedgerQuery) async throws -> RawResult {
        try await self.query(query, at: .volatileTip)
    }

    /// Query the ledger at a specific chain point.
    ///
    /// Internally: acquires a snapshot at `point` → runs the query → releases.
    ///
    /// - Parameters:
    ///   - query: The pre-encoded era-tagged ledger query.
    ///   - point: The chain snapshot to acquire.
    /// - Returns: The era-tagged result from the node.
    /// - Throws: `LocalStateQueryError.acquireFailed` if the node cannot serve
    ///   the requested point, or a `ProtocolError` on protocol violations.
    public func query(_ query: LedgerQuery, at point: AcquirePoint) async throws -> RawResult {
        try await session().exchange { [logger] driver, caller in
            try await Self.query(query, at: point, driver: driver, caller: caller, logger: logger)
        }
    }

    // MARK: - Private

    private static func query(
        _ query: LedgerQuery,
        at point: AcquirePoint,
        driver: ProtocolDriver<LocalStateQueryCodec>,
        caller: ProtocolSession<LocalStateQueryCodec>.Caller,
        logger: Logger
    ) async throws -> RawResult {
        let rawQuery = query.rawQuery
        let start    = DispatchTime.now()

        // ── Step 1: Acquire ──────────────────────────────────────────────────
        let acquireMsg: LocalStateQueryMessage
        switch point {
        case .volatileTip:      acquireMsg = .acquireVolatileTip
        case .specific(let p): acquireMsg = .acquire(p)
        }

        logger.debug("LocalStateQuery: acquiring", metadata: ["point": "\(point)"])

        try await driver.send(acquireMsg) { state in
            guard let s = state as? LocalStateQueryState else { return state }
            return try s.afterSend(acquireMsg)
        }

        let acquireResponse = try await driver.receive { msg, state in
            guard let s = state as? LocalStateQueryState else { return state }
            return try s.afterReceive(msg)
        }

        switch acquireResponse {
        case .acquired:
            logger.debug("LocalStateQuery: acquired")

        case .failure(let f):
            logger.warning("LocalStateQuery: acquire failed", metadata: ["reason": "\(f)"])
            throw LocalStateQueryError.acquireFailed(f)

        default:
            throw ProtocolError.invalidTransition(
                protocol: "localStateQuery",
                state: "acquiring",
                message: String(describing: acquireResponse)
            )
        }

        // Do not make the node work for a call that was cancelled.
        if caller.hasLeft {
            try await release(driver: driver)
            throw CancellationError()
        }

        // ── Step 2: Query ────────────────────────────────────────────────────
        logger.debug("LocalStateQuery: sending query", metadata: [
            "era":   "\(rawQuery.era)",
            "bytes": "\(rawQuery.rawCBOR.readableBytes)"
        ])

        try await driver.send(.query(rawQuery)) { state in
            guard let s = state as? LocalStateQueryState else { return state }
            return try s.afterSend(.query(rawQuery))
        }

        let queryResponse = try await driver.receive { msg, state in
            guard let s = state as? LocalStateQueryState else { return state }
            return try s.afterReceive(msg)
        }

        if case .eraMismatch(let queryEra, let ledgerEra) = queryResponse {
            logger.warning("LocalStateQuery: era mismatch", metadata: [
                "queryEra": "\(queryEra)", "ledgerEra": "\(ledgerEra)"
            ])
            try await release(driver: driver)
            throw LocalStateQueryError.eraMismatch(queryEra: queryEra, ledgerEra: ledgerEra)
        }

        guard case .result(let rawResult) = queryResponse else {
            throw ProtocolError.invalidTransition(
                protocol: "localStateQuery",
                state: "querying",
                message: String(describing: queryResponse)
            )
        }

        logger.debug("LocalStateQuery: received result", metadata: [
            "era":   "\(rawResult.era)",
            "bytes": "\(rawResult.rawCBOR.readableBytes)"
        ])

        // ── Step 3: Release ──────────────────────────────────────────────────
        try await release(driver: driver)

        CardanoMetrics
            .timer(CardanoMetrics.queryDurationSeconds, dimensions: [("query", "raw")])
            .recordNanoseconds(DispatchTime.nanosecondsSince(start))

        return rawResult
    }

    private static func release(driver: ProtocolDriver<LocalStateQueryCodec>) async throws {
        try await driver.send(.release) { state in
            guard let s = state as? LocalStateQueryState else { return state }
            return try s.afterSend(.release)
        }
    }

    private func session() -> ProtocolSession<LocalStateQueryCodec> {
        demux.session(
            protocolID: MuxSDU.ProtocolID.localStateQuery, channel: channel,
            codec: LocalStateQueryCodec(), idle: LocalStateQueryState.idle,
            protocolName: "localStateQuery", logger: logger)
    }
}
