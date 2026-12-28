public struct ProtocolConfig: Codable, Sendable {
    /// NtN versions to propose in Handshake, highest-preferred first.
    ///
    /// Defaults to `NodeToNodeVersion.supported` (v15, v14).
    public var ntnVersions: [UInt16] = NodeToNodeVersion.supported
    /// NtC versions to propose in Handshake, highest-preferred first.
    /// Wire values include bit 15 (0x8000) per spec §3.1.
    ///
    /// Defaults to every NtC version this library knows how to encode against,
    /// from v23 down to the legacy v9.  The handshake decoder picks the
    /// highest mutually supported version; query factories in
    /// `LedgerQuery+Typed.swift` switch wire form per the negotiated version
    /// (see `NtcQueryGate`), so the same default works on cardano-node 10.6.x
    /// (v22), 10.7.0+ (v23), and any older binary that still advertises
    /// v9..v21.
    public var ntcVersions: [UInt16] = NodeToClientVersion.allKnown
    /// Max SDU payload size for NtN connections in bytes
    public var ntnMaxSDUSize: Int = 12_288
    /// Max SDU payload size for NtC connections in bytes
    public var ntcMaxSDUSize: Int = 12_288
    /// Seconds between KeepAlive probes on NtN connections
    public var keepAliveIntervalSeconds: Double = 60.0
    /// Seconds to wait for a KeepAlive response before declaring the connection dead
    public var keepAliveTimeoutSeconds: Double = 10.0
    /// Peer-sharing willingness advertised in the NtN handshake (§3.11).
    ///
    /// - `0` = `PeerSharingDisabled` — refuse inbound share requests; the
    ///   peer-sharing mini-protocol server is not run.
    /// - `1` = `PeerSharingEnabled` — accept and respond to share requests.
    ///
    /// The flag is only included in proposed version data for NtN ≥ 11.
    /// A client can still issue outbound `MsgShareRequest` calls regardless
    /// of its own advertised value, but the **remote** peer must advertise
    /// `1` for it to run a peer-sharing server.
    ///
    /// Sent as `0` while `initiatorOnly` is `true`, as upstream does.
    public var peerSharing: UInt8 = 0
    /// Diffusion mode advertised in the NtN handshake.
    ///
    /// - `true` (default) — `InitiatorOnly`: the remote must not start
    ///   mini-protocols towards us. Right for this library's clients, which
    ///   run no responder side. Upstream nodes also disable peer sharing with
    ///   InitiatorOnly peers from v13.
    /// - `false` — `InitiatorAndResponder`: the connection may be used in both
    ///   directions. A relay may then start its own protocols on it. Nothing
    ///   answers them on a `NodeToNodeConnection`, which is closed when that
    ///   happens. Needed, together with `peerSharing = 1`, to ask a node for
    ///   peers with `NodeToNodeConnection.peerSharing()`.
    public var initiatorOnly: Bool = true
    /// Largest message accepted in each protocol state.
    public var messageSizeLimits = MessageSizeLimits()
    /// Time limits for NtN peers.
    public var replyTimeLimits = ReplyTimeLimits()
    /// Limits on received data that no client has read yet.
    public var inboundQueueLimits = InboundQueueLimits()
    /// Limits on the result of one BlockFetch call.
    public var fetchLimits = FetchLimits()

    public init() {}

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case ntnVersions
        case ntcVersions
        case ntnMaxSDUSize
        case ntcMaxSDUSize
        case keepAliveIntervalSeconds
        case keepAliveTimeoutSeconds
        case peerSharing
        case initiatorOnly
        case messageSizeLimits
        case replyTimeLimits
        case inboundQueueLimits
        case fetchLimits
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var value = ProtocolConfig()
        if let v = try c.decodeIfPresent([UInt16].self, forKey: .ntnVersions) { value.ntnVersions = v }
        if let v = try c.decodeIfPresent([UInt16].self, forKey: .ntcVersions) { value.ntcVersions = v }
        if let v = try c.decodeIfPresent(Int.self, forKey: .ntnMaxSDUSize) { value.ntnMaxSDUSize = v }
        if let v = try c.decodeIfPresent(Int.self, forKey: .ntcMaxSDUSize) { value.ntcMaxSDUSize = v }
        if let v = try c.decodeIfPresent(Double.self, forKey: .keepAliveIntervalSeconds) {
            value.keepAliveIntervalSeconds = v
        }
        if let v = try c.decodeIfPresent(Double.self, forKey: .keepAliveTimeoutSeconds) {
            value.keepAliveTimeoutSeconds = v
        }
        if let v = try c.decodeIfPresent(UInt8.self, forKey: .peerSharing) { value.peerSharing = v }
        if let v = try c.decodeIfPresent(Bool.self, forKey: .initiatorOnly) { value.initiatorOnly = v }
        if let v = try c.decodeIfPresent(MessageSizeLimits.self, forKey: .messageSizeLimits) {
            value.messageSizeLimits = v
        }
        if let v = try c.decodeIfPresent(ReplyTimeLimits.self, forKey: .replyTimeLimits) {
            value.replyTimeLimits = v
        }
        if let v = try c.decodeIfPresent(InboundQueueLimits.self, forKey: .inboundQueueLimits) {
            value.inboundQueueLimits = v
        }
        if let v = try c.decodeIfPresent(FetchLimits.self, forKey: .fetchLimits) { value.fetchLimits = v }
        self = value
    }
}
