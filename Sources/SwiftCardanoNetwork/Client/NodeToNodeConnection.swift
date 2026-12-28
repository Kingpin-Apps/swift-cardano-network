import Logging
import NIOCore

/// A fully-negotiated Node-to-Node (NtN) connection exposing all four NtN
/// mini-protocol clients.
///
/// Obtain an instance via `CardanoNode.connectToNode(config:group:)`.
///
/// A KeepAlive probe loop is automatically started on construction and runs in
/// the background until `close()` is called. The first probe is sent at once,
/// because a relay closes a connection on which no protocol is started within a
/// few seconds (5 in the reference node). If a probe fails (the peer stops
/// answering), the connection is closed so that open streams end with an
/// error instead of waiting forever. The loop only looks at KeepAlive replies.
/// The other protocols have their own time limits, in
/// `ProtocolConfig.replyTimeLimits`. Set
/// `ProtocolConfig.keepAliveIntervalSeconds` to `0` to turn the loop off, then
/// start a protocol soon after connecting, and
/// call `keepAlive(timeoutSeconds:)` to time a single probe.
///
/// ```swift
/// let connection = try await CardanoNode.connectToNode(config: .mainnet)
/// defer { await connection.close() }
///
/// // Stream block headers from the current tip
/// for try await event in connection.chainSync.follow() {
///     if case .rollForward(let block, _) = event {
///         // Download the full body if needed
///         let bodies = try await connection.blockFetch.fetch(
///             from: .blockPoint(slot: block.era, hash: block.rawCBOR.getBytes(at: 0, length: 32)!),
///             to:   .blockPoint(slot: block.era, hash: block.rawCBOR.getBytes(at: 0, length: 32)!)
///         )
///     }
/// }
///
/// // Serve pending transactions to the remote peer
/// try await connection.txSubmission2.run(provider: myMempool)
/// ```
///
/// - Note: NtN ChainSync streams **block headers** only.  Use `blockFetch` to
///   retrieve full block bodies.  LocalTxSubmission, LocalStateQuery, and
///   LocalTxMonitor are NtC-only; use `NodeToClientConnection` for those.
public struct NodeToNodeConnection: Sendable {

    /// The underlying NIO channel.  Close via `close()` rather than directly.
    public let channel: Channel

    /// The underlying demultiplexer.  Exposed internally so that dummy-protocol
    /// clients (`ReqRespClient`, ad-hoc `PingPongClient`) can be instantiated
    /// on demand via `reqResp(codec:)`.
    let demux: DemuxHandler

    /// The result of the NtN Handshake, when the connection was negotiated.
    /// `nil` for `connectToNodeWithoutHandshake` sessions. Used by
    /// `peerSharing()` to gate availability per §3.11.5.
    public let negotiatedVersion: NegotiatedVersion?

    // MARK: - Mini-protocol clients

    /// ChainSync — streams block headers (fetch bodies separately via `blockFetch`).
    public let chainSync: ChainSyncClient

    /// BlockFetch — downloads complete block bodies for a requested point range.
    public let blockFetch: BlockFetchClient

    /// TxSubmission2 — pull-based transaction propagation with the remote peer.
    public let txSubmission2: TxSubmission2Client

    // MARK: - Internal state

    /// The KeepAlive client shared by the background loop and `keepAlive()`.
    /// `nil` when the connection was created with `startKeepAlive: false`.
    private let keepAliveClient: KeepAliveClient?

    /// Default timeout for `keepAlive(timeoutSeconds:)`.
    private let keepAliveTimeoutSeconds: Double

    /// The background KeepAlive probe task. `nil` when the connection was
    /// created with `startKeepAlive: false` (for example, for dummy-protocol
    /// sessions that do not negotiate the full NtN suite) or when
    /// `keepAliveIntervalSeconds` is `0` or less.
    private let _keepAliveTask: Task<Void, Never>?

    // MARK: - Init

    /// Wrap a channel you connected and negotiated yourself.
    ///
    /// ``CardanoNode/connectToNode(config:group:)`` does all three steps in
    /// one call. Do them yourself when you need to time or bound each step
    /// separately — for example, to tell a host that never accepts the TCP
    /// connection from a busy node that is slow to answer the handshake:
    ///
    /// ```swift
    /// let (channel, demux) = try await TCPTransport(
    ///     config: config.connection, protocolConfig: config.protocol,
    ///     group: MultiThreadedEventLoopGroup.singleton
    /// ).connect()
    /// let negotiated = try await HandshakeClient(
    ///     channel: channel, demux: demux, config: config.protocol, mode: .nodeToNode
    /// ).negotiate(networkMagic: config.connection.networkMagic)
    /// let connection = NodeToNodeConnection(
    ///     channel: channel, demux: demux,
    ///     protocolConfig: config.protocol, negotiatedVersion: negotiated
    /// )
    /// ```
    ///
    /// Create at most one connection per channel: each mini-protocol client
    /// registers its protocol ID with `demux`.
    ///
    /// - Parameters:
    ///   - channel: A connected channel, from `TCPTransport.connect()`.
    ///   - demux: The demultiplexer returned with `channel`.
    ///   - protocolConfig: Supplies the KeepAlive interval and timeout.
    ///   - negotiatedVersion: The result of the NtN handshake on `channel`.
    ///     Peer sharing needs it; pass `nil` only for handshake-less sessions.
    ///   - startKeepAlive: When `true` (the default) a KeepAlive probe loop
    ///     is started in the background. Set to `false` for connections that
    ///     only speak dummy protocols — the remote will not have a KeepAlive
    ///     responder and the probes would error.
    public init(
        channel: Channel,
        demux: DemuxHandler,
        protocolConfig: ProtocolConfig,
        negotiatedVersion: NegotiatedVersion? = nil,
        startKeepAlive: Bool = true
    ) {
        self.channel = channel
        self.demux = demux
        self.negotiatedVersion = negotiatedVersion
        self.chainSync = ChainSyncClient(channel: channel, demux: demux)
        self.blockFetch = BlockFetchClient(channel: channel, demux: demux)
        self.txSubmission2 = TxSubmission2Client(channel: channel, demux: demux)

        self.keepAliveTimeoutSeconds = protocolConfig.keepAliveTimeoutSeconds

        guard startKeepAlive else {
            self.keepAliveClient = nil
            self._keepAliveTask = nil
            return
        }

        let client = KeepAliveClient(channel: channel, demux: demux)
        self.keepAliveClient = client

        let interval = protocolConfig.keepAliveIntervalSeconds
        let timeout = protocolConfig.keepAliveTimeoutSeconds
        guard interval > 0 else {
            self._keepAliveTask = nil
            return
        }
        self._keepAliveTask = Task {
            let logger = LoggerFactory.logger(subsystem: "keepalive")
            do {
                while !Task.isCancelled {
                    // A probe of the app that gave up early says nothing
                    // about the peer, so wait for its response.
                    _ = try await client.probe(timeoutSeconds: timeout, waitsForOwedReply: true)
                    try await Task.sleep(nanoseconds: nanoseconds(fromSeconds: interval))
                }
            } catch is CancellationError {
                // close() was called.
            } catch {
                // The peer stopped answering: close so that open streams fail
                // instead of waiting forever on a dead connection.
                logger.error("KeepAlive failed; closing connection", metadata: ["error": "\(error)"])
                try? await channel.close()
            }
        }
    }

    // MARK: - KeepAlive

    /// Send one KeepAlive probe and return its round-trip time.
    ///
    /// Shares the KeepAlive protocol with the background loop; if a probe is
    /// already in flight this call waits for it first.
    ///
    /// - Parameter timeoutSeconds: How long to wait for the response.
    ///   Defaults to `ProtocolConfig.keepAliveTimeoutSeconds`.
    /// - Throws: `KeepAliveError.timeout` if the peer does not answer in time,
    ///   `KeepAliveError.cookieMismatch` on a wrong echo,
    ///   `ProtocolError.replyPending` while the response to an earlier probe is
    ///   still missing, or
    ///   `KeepAliveUnavailableError` for a connection created without
    ///   KeepAlive.
    public func keepAlive(timeoutSeconds: Double? = nil) async throws -> Duration {
        guard let keepAliveClient else { throw KeepAliveUnavailableError() }
        return try await keepAliveClient.probe(timeoutSeconds: timeoutSeconds ?? keepAliveTimeoutSeconds)
    }

    // MARK: - Peer Sharing (§3.11)

    /// Construct a `PeerSharingClient` for this connection.
    ///
    /// Per §3.11.5, peer sharing is only available when:
    /// * the negotiated NtN version is ≥ 14, **and**
    /// * the remote advertised `peerSharing == 1` (`PeerSharingEnabled`)
    ///   in its handshake reply.
    ///
    /// When either precondition fails this method throws
    /// `PeerSharingError.unsupported`. It also throws if the connection was
    /// created via `CardanoNode.connectToNodeWithoutHandshake` (no negotiated
    /// version is available).
    ///
    /// To make outbound peer-sharing requests succeed against a real
    /// `cardano-node`, set `config.protocol.peerSharing = 1` and
    /// `config.protocol.initiatorOnly = false` in the
    /// `CardanoNetworkConfiguration` before calling `connectToNode` so the
    /// remote sees the local side advertising willingness. The remote may then
    /// also start protocols of its own, which ends the connection, because it
    /// runs no responders: use such a connection for the request only.
    public func peerSharing() throws -> PeerSharingClient {
        guard let negotiated = negotiatedVersion else {
            throw PeerSharingError.unsupported(version: 0, peerSharingFlag: nil)
        }
        return try PeerSharingClient(
            channel: channel,
            demux: demux,
            negotiatedVersion: negotiated
        )
    }

    // MARK: - Lifecycle

    /// Close the underlying connection gracefully.
    ///
    /// Cancels the KeepAlive probe loop (if running), sends KeepAlive
    /// `MsgDone` when the protocol is idle, and then closes the NIO channel.
    /// Always ends within about a second, also when the peer does not read, and
    /// ends every open call and stream. Safe to call multiple times.
    public func close() async {
        _keepAliveTask?.cancel()
        if let keepAliveClient, channel.isActive {
            // Tell the peer we are done with KeepAlive, but never let a slow
            // peer hold up the close: a blocked write ends only when the
            // channel is closed.
            await runWithin(seconds: 1) { await keepAliveClient.done() }
        }
        try? await channel.close()
    }
}
