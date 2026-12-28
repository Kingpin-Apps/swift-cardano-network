/// The largest message accepted in each protocol state, in bytes.
///
/// The node-to-node defaults are those of the reference node. A longer message
/// ends the connection.
public struct MessageSizeLimits: Codable, Sendable, Equatable {
    /// Most node-to-node states.
    public var standardBytes: Int = 65_535
    /// Block bodies, and lists of transaction ids or transactions.
    public var bulkBytes: Int = 2_500_000
    /// The node-to-node handshake and peer sharing.
    public var smallBytes: Int = 5_760
    /// Every node-to-client message. `nil`, the default, means no limit: the
    /// peer is the user's own node, and large ledger answers are valid.
    public var nodeToClientBytes: Int?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = Self()
        standardBytes = try c.decodeIfPresent(Int.self, forKey: .standardBytes) ?? base.standardBytes
        bulkBytes = try c.decodeIfPresent(Int.self, forKey: .bulkBytes) ?? base.bulkBytes
        smallBytes = try c.decodeIfPresent(Int.self, forKey: .smallBytes) ?? base.smallBytes
        nodeToClientBytes = try c.decodeIfPresent(Int.self, forKey: .nodeToClientBytes)
    }
}

/// How long to wait for a node-to-node peer, in seconds.
///
/// The defaults for replies are those of the reference node. When a limit
/// passes, the connection is closed and the call throws
/// `ProtocolError.timeout`. Set a limit to `0` to turn it off.
/// Node-to-client calls have no time limit.
public struct ReplyTimeLimits: Codable, Sendable, Equatable {
    /// The answer to the version proposal.
    public var handshakeSeconds: Double = 10
    /// The answer to ChainSync `FindIntersect`.
    public var chainSyncIntersectSeconds: Double = 10
    /// The first answer to ChainSync `RequestNext`: an event, or `AwaitReply`
    /// when the client has reached the tip.
    public var chainSyncNextSeconds: Double = 10
    /// The next event after `AwaitReply`. The network can go without a block for
    /// some minutes, so this only detects a peer that is stuck.
    public var chainSyncTipSeconds: Double = 911
    /// Each BlockFetch message of a requested range. Also how long the connection
    /// may stop reading because received blocks are not taken.
    public var blockFetchSeconds: Double = 60
    /// The answer to a peer-sharing request.
    public var peerSharingSeconds: Double = 60
    /// Writing one message, which waits while the peer does not read.
    public var sendSeconds: Double = 60

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = Self()
        func read(_ key: CodingKeys, _ fallback: Double) throws -> Double {
            try c.decodeIfPresent(Double.self, forKey: key) ?? fallback
        }
        handshakeSeconds = try read(.handshakeSeconds, base.handshakeSeconds)
        chainSyncIntersectSeconds = try read(.chainSyncIntersectSeconds, base.chainSyncIntersectSeconds)
        chainSyncNextSeconds = try read(.chainSyncNextSeconds, base.chainSyncNextSeconds)
        chainSyncTipSeconds = try read(.chainSyncTipSeconds, base.chainSyncTipSeconds)
        blockFetchSeconds = try read(.blockFetchSeconds, base.blockFetchSeconds)
        peerSharingSeconds = try read(.peerSharingSeconds, base.peerSharingSeconds)
        sendSeconds = try read(.sendSeconds, base.sendSeconds)
    }
}

/// How much unread data is held for one node-to-node protocol, in bytes.
///
/// A peer that sends more than the reader takes is disconnected. For blocks that
/// `BlockFetchClient` asked for, the connection stops reading at half of the
/// limit instead, until they are taken.
/// Node-to-client protocols have no limit.
public struct InboundQueueLimits: Codable, Sendable, Equatable {
    /// Every protocol except BlockFetch.
    public var standardBytes: Int = 462_000
    /// BlockFetch, where the peer sends block after block.
    public var blockFetchBytes: Int = 23_068_694

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = Self()
        standardBytes = try c.decodeIfPresent(Int.self, forKey: .standardBytes) ?? base.standardBytes
        blockFetchBytes = try c.decodeIfPresent(Int.self, forKey: .blockFetchBytes) ?? base.blockFetchBytes
    }

    func maxBytes(protocolID: UInt16) -> Int? {
        switch protocolID {
        case MuxSDU.ProtocolID.blockFetch:
            return blockFetchBytes
        case MuxSDU.ProtocolID.handshake, MuxSDU.ProtocolID.chainSync,
            MuxSDU.ProtocolID.txSubmission2, MuxSDU.ProtocolID.keepAlive,
            MuxSDU.ProtocolID.peerSharing:
            return standardBytes
        default:
            return nil
        }
    }
}

/// How much one `BlockFetchClient.fetch` call may collect.
///
/// The result is held in memory. Split a longer range into several calls, or
/// raise the limits. A call that passes `maxBlocks` or `maxBytes` throws; the
/// connection stays open.
public struct FetchLimits: Codable, Sendable, Equatable {
    public var maxBlocks: Int = 10_000
    public var maxBytes: Int = 268_435_456
    /// How much of a batch is read only to throw it away, after its call passed a
    /// limit or was cancelled. The connection is closed when more follows.
    public var maxDiscardedBytes: Int = 268_435_456

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let base = Self()
        maxBlocks = try c.decodeIfPresent(Int.self, forKey: .maxBlocks) ?? base.maxBlocks
        maxBytes = try c.decodeIfPresent(Int.self, forKey: .maxBytes) ?? base.maxBytes
        maxDiscardedBytes =
            try c.decodeIfPresent(Int.self, forKey: .maxDiscardedBytes) ?? base.maxDiscardedBytes
    }
}
