import NIOCore
import Logging
import Metrics

/// Performs the Handshake mini-protocol exchange and returns the negotiated version.
///
/// Usage:
/// ```swift
/// let client = HandshakeClient(channel: channel, demux: demux, config: config, mode: .nodeToClient)
/// let version = try await client.negotiate()
/// ```
///
/// A node-to-node peer must answer within `ReplyTimeLimits.handshakeSeconds`.
/// When the handshake fails, close the channel: it cannot be used any more.
public struct HandshakeClient: Sendable {
    private let channel: Channel
    private let demux: DemuxHandler
    private let config: ProtocolConfig
    private let mode: HandshakeCodec.Mode
    private let logger: Logger

    public init(
        channel: Channel,
        demux: DemuxHandler,
        config: ProtocolConfig,
        mode: HandshakeCodec.Mode,
        logger: Logger = LoggerFactory.logger(subsystem: "handshake")
    ) {
        self.channel = channel
        self.demux = demux
        self.config = config
        self.mode = mode
        self.logger = logger
    }

    /// Propose all configured versions; return the negotiated result or throw.
    public func negotiate(networkMagic: UInt32) async throws -> NegotiatedVersion {
        let startNanos = DispatchTime.now().uptimeNanoseconds

        let codec = HandshakeCodec(mode: mode)
        let (stream, status) = demux.registerWithStatus(protocolID: MuxSDU.ProtocolID.handshake)

        let driver = ProtocolDriver(
            channel: channel,
            codec: codec,
            protocolID: MuxSDU.ProtocolID.handshake,
            initialState: HandshakeState.start,
            inboundStream: stream,
            protocolName: "handshake",
            logger: logger,
            limits: limits,
            inboundStatus: status
        )

        let versions = Self.versionMap(config: config, mode: mode, networkMagic: networkMagic)

        logger.debug("Proposing handshake versions", metadata: [
            "versions": "\(Array(versions.keys).sorted(by: >))"
        ])

        try await driver.send(.proposeVersions(versions)) { state in
            guard let s = state as? HandshakeState else { return state }
            return try s.afterSend(.proposeVersions(versions))
        }

        let response = try await driver.receive { message, state in
            guard let s = state as? HandshakeState else { return state }
            return try s.afterReceive(message)
        }

        let elapsedNanos = DispatchTime.now().uptimeNanoseconds - startNanos
        CardanoMetrics
            .timer(CardanoMetrics.handshakeDurationSeconds, dimensions: [("network", networkLabel)])
            .recordNanoseconds(Int64(elapsedNanos))

        switch response {
        case .acceptVersion(let version, let vd):
            let negotiated = NegotiatedVersion(version: version, versionData: vd)
            do {
                try negotiated.validate(proposed: versions.keys, networkMagic: networkMagic)
            } catch {
                logger.error("Handshake answer does not match the proposal", metadata: ["error": "\(error)"])
                CardanoMetrics
                    .counter(CardanoMetrics.handshakeTotal, dimensions: [("network", networkLabel), ("result", "invalid")])
                    .increment()
                throw error
            }
            logger.info("Handshake accepted", metadata: [
                "version": "\(version)",
                "networkMagic": "\(networkMagic)"
            ])
            CardanoMetrics
                .counter(CardanoMetrics.handshakeTotal, dimensions: [("network", networkLabel), ("result", "accepted")])
                .increment()
            return negotiated

        case .refuse(let reason):
            logger.error("Handshake refused", metadata: [
                "reason": "\(reason)",
                "versions": "\(Array(versions.keys).sorted(by: >))"
            ])
            CardanoMetrics
                .counter(CardanoMetrics.handshakeTotal, dimensions: [("network", networkLabel), ("result", "refused")])
                .increment()
            throw HandshakeError.refused(reason)

        case .proposeVersions:
            throw ProtocolError.invalidTransition(
                protocol: "handshake",
                state: "proposed",
                message: "proposeVersions"
            )
        }
    }

    /// Ask the node which versions it supports instead of negotiating one.
    ///
    /// Proposes the configured versions with `query = true`. A node that
    /// honours the query answers with its full version table and then closes
    /// the connection, so the channel cannot be used afterwards.
    ///
    /// Query needs NtN v13+ or NtC v15+. If the node accepts a version instead
    /// of replying with its table, the single accepted version is returned.
    ///
    /// - Returns: The node's versions, highest first.
    /// - Throws: `HandshakeError.refused` if the node refuses the proposal.
    public func queryVersions(networkMagic: UInt32) async throws -> [QueriedVersion] {
        let (stream, status) = demux.registerWithStatus(protocolID: MuxSDU.ProtocolID.handshake)
        let driver = ProtocolDriver(
            channel: channel,
            codec: HandshakeQueryCodec(mode: mode),
            protocolID: MuxSDU.ProtocolID.handshake,
            initialState: HandshakeState.start,
            inboundStream: stream,
            protocolName: "handshake",
            logger: logger,
            limits: limits,
            inboundStatus: status
        )

        let versions = Self.versionMap(config: config, mode: mode, networkMagic: networkMagic, query: true)
        logger.debug("Querying handshake versions", metadata: [
            "versions": "\(Array(versions.keys).sorted(by: >))"
        ])

        try await driver.send(.proposeVersions(versions)) { _ in HandshakeState.proposed }
        let response = try await driver.receive { message, _ in
            switch message {
            case .queryReply, .acceptVersion: return HandshakeState.accepted
            case .refuse: return HandshakeState.refused
            case .proposeVersions:
                throw ProtocolError.invalidTransition(
                    protocol: "handshake", state: "proposed", message: "proposeVersions"
                )
            }
        }

        switch response {
        case .queryReply(let table):
            return table
        case .acceptVersion(let version, let vd, let peras):
            try NegotiatedVersion(version: version, versionData: vd)
                .validate(proposed: versions.keys, networkMagic: networkMagic)
            return [QueriedVersion(version: version, versionData: vd, perasSupport: peras)]
        case .refuse(let reason):
            throw HandshakeError.refused(reason)
        case .proposeVersions:
            throw ProtocolError.invalidTransition(protocol: "handshake", state: "proposed", message: "proposeVersions")
        }
    }

    // MARK: - Helpers

    private var limits: ProtocolLimits {
        mode == .nodeToNode
            ? .limits(protocolID: MuxSDU.ProtocolID.handshake, config: config)
            : .localHandshake(config: config)
    }

    private var networkLabel: String { mode == .nodeToNode ? "ntn" : "ntc" }

    /// The version map proposed for `config` and `mode`.
    static func versionMap(
        config: ProtocolConfig,
        mode: HandshakeCodec.Mode,
        networkMagic: UInt32,
        query: Bool = false
    ) -> [UInt16: HandshakeVersionData] {
        let versions = mode == .nodeToNode ? config.ntnVersions : config.ntcVersions
        return Dictionary(versions.map { v in
            switch mode {
            case .nodeToNode:
                // Upstream disables peer sharing for InitiatorOnly peers (v13+).
                let peerSharing: UInt8? = v >= NodeToNodeVersion.v11
                    ? (config.initiatorOnly ? 0 : config.peerSharing)
                    : nil
                let queryFlag: Bool? = v >= NodeToNodeVersion.v13 ? query : nil
                return (v, HandshakeVersionData.nodeToNode(
                    networkMagic: networkMagic,
                    initiatorOnly: config.initiatorOnly,
                    peerSharing: peerSharing,
                    query: queryFlag
                ))
            case .nodeToClient:
                return (v, HandshakeVersionData.nodeToClient(networkMagic: networkMagic, query: query))
            }
        }, uniquingKeysWith: { first, _ in first })
    }
}

import Dispatch
