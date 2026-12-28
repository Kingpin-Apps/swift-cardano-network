/// What a `ProtocolDriver` accepts from the remote, by protocol state.
///
/// The default, `none`, sets no limits.
public struct ProtocolLimits: Sendable {
    /// The largest message, in bytes, accepted in a state. `nil` means no limit.
    public var maxMessageBytes: @Sendable (any ProtocolState) -> Int?
    /// How long to wait for a message in a state. `nil` or `0` means no limit.
    public var receiveSeconds: @Sendable (any ProtocolState) -> Double?
    /// How long writing a message may take. `nil` or `0` means no limit.
    public var sendSeconds: Double?
    /// Whether to close the connection when the remote sends something that
    /// cannot be decoded or is not allowed in the current state.
    public var closesOnViolation: Bool

    public init(
        maxMessageBytes: @escaping @Sendable (any ProtocolState) -> Int? = { _ in nil },
        receiveSeconds: @escaping @Sendable (any ProtocolState) -> Double? = { _ in nil },
        sendSeconds: Double? = nil,
        closesOnViolation: Bool = false
    ) {
        self.maxMessageBytes = maxMessageBytes
        self.receiveSeconds = receiveSeconds
        self.sendSeconds = sendSeconds
        self.closesOnViolation = closesOnViolation
    }

    public static let none = ProtocolLimits()
}

extension ProtocolLimits {
    /// The limits that `config` sets for one mini-protocol.
    static func limits(protocolID: UInt16, config: ProtocolConfig) -> ProtocolLimits {
        let sizes = config.messageSizeLimits
        let times = config.replyTimeLimits

        /// Limits for a remote peer that is not trusted.
        func remote(
            bytes: @escaping @Sendable (any ProtocolState) -> Int?,
            seconds: @escaping @Sendable (any ProtocolState) -> Double? = { _ in nil }
        ) -> ProtocolLimits {
            ProtocolLimits(
                maxMessageBytes: bytes, receiveSeconds: seconds,
                sendSeconds: times.sendSeconds, closesOnViolation: true)
        }

        switch protocolID {
        case MuxSDU.ProtocolID.handshake:
            return remote(bytes: { _ in sizes.smallBytes }, seconds: { _ in times.handshakeSeconds })
        case MuxSDU.ProtocolID.chainSync:
            return remote(bytes: { _ in sizes.standardBytes }, seconds: { state in
                switch state as? ChainSyncState {
                case .intersect: return times.chainSyncIntersectSeconds
                case .canAwait: return times.chainSyncNextSeconds
                case .mustReply: return times.chainSyncTipSeconds
                default: return nil
                }
            })
        case MuxSDU.ProtocolID.blockFetch:
            return remote(
                bytes: { ($0 as? BlockFetchState) == .streaming ? sizes.bulkBytes : sizes.standardBytes },
                seconds: { _ in times.blockFetchSeconds })
        case MuxSDU.ProtocolID.peerSharing:
            return remote(bytes: { _ in sizes.smallBytes }, seconds: { _ in times.peerSharingSeconds })
        case MuxSDU.ProtocolID.keepAlive, MuxSDU.ProtocolID.txSubmission2:
            // KeepAlive probes carry their own time limit, and a TxSubmission2
            // server may stay silent for as long as it wants nothing.
            return remote(bytes: { _ in sizes.standardBytes })
        case MuxSDU.ProtocolID.ntcChainSync, MuxSDU.ProtocolID.localTxSubmission,
            MuxSDU.ProtocolID.localStateQuery, MuxSDU.ProtocolID.localTxMonitor:
            return ProtocolLimits(maxMessageBytes: { _ in sizes.nodeToClientBytes })
        default:
            return .none
        }
    }

    /// The node-to-client handshake, which has no time limit.
    static func localHandshake(config: ProtocolConfig) -> ProtocolLimits {
        let bytes = config.messageSizeLimits.nodeToClientBytes
        return ProtocolLimits(maxMessageBytes: { _ in bytes })
    }
}
