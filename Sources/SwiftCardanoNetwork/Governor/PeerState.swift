import Foundation

/// All state the `OutboundGovernor` tracks for one peer, mirroring
/// `pallas-network2`'s `InitiatorState`.
///
/// `PeerState` is a value type. The governor mutates it via `inout` parameters
/// passed to `PeerVisitor` hooks and serialises mutation through actor
/// isolation. Each per-protocol state machine is the same value type already
/// used by the existing `XClient` types — there is no duplication.
public struct PeerState: @unchecked Sendable {

    // MARK: - Connection lifecycle

    public var connection:        ConnectionState
    public var promotion:         PromotionTag
    public var negotiatedVersion: NegotiatedVersion?

    // MARK: - Per-protocol state machines

    public var handshake:    HandshakeState
    public var keepAlive:    KeepAliveState
    public var peerSharing:  PeerSharingState
    public var chainSync:    ChainSyncState
    public var blockFetch:   BlockFetchState
    public var txSubmission: TxSubmission2State

    // MARK: - Governor bookkeeping

    /// Set when a peer commits a wire-protocol violation (illegal transition,
    /// codec error, oversize SDU, etc). The `PromotionBehavior` consumes this
    /// to trigger an immediate ban.
    public var violation: Bool

    /// Number of errors that are the peer's fault, but are no reason for an
    /// immediate ban, since it last answered a keep-alive. `PromotionBehavior`
    /// bans the peer when `errorCount > maxErrorCount`. Failed dials, lost
    /// connections and timeouts are not counted; see `failureCount`.
    public var errorCount: UInt32

    /// Last time a message was observed from this peer, for diagnostic purposes.
    public var lastSeen: Date?

    /// The most recent un-drained `MsgSharePeers` response from this peer.
    ///
    /// Set by the governor's inbound-apply layer when a `sharePeers` message
    /// arrives; drained by `DiscoveryBehavior` and reset to `nil`. Mirrors
    /// `pallas-network2`'s `peersharing::State::Idle(Response(peers))` —
    /// our wire-codec layer does not carry the response inside the state
    /// machine, so we stash it here.
    public var peerSharingResponse: [PeerAddress]?

    /// Cookie counter used by `KeepAliveBehavior` to issue the next probe.
    /// Wraps at `UInt16.max`. Per-peer so cookies stay predictable in tests.
    public var keepAliveNextCookie: UInt16

    /// The cookie the local side most recently sent and is awaiting a
    /// response for. Set by `KeepAliveBehavior.housekeeping`; cleared by
    /// the governor's inbound-apply layer when a matching response arrives.
    public var keepAliveCookieInFlight: UInt16?

    /// A pending un-answered `MsgShareRequest` from the remote peer (§3.11.6).
    ///
    /// Set by the governor's inbound-apply layer when an inbound
    /// `MsgShareRequest(amount)` arrives. `PeerSharingResponderBehavior`
    /// consumes it on the next visitor pass, emits
    /// `GovernorEvent.peersRequested`, and clears the field (`shareReplyDue`
    /// stays set until the reply is sent) — the
    /// application is then responsible for calling
    /// `OutboundGovernor.replyPeerShare(_:peers:)` to send `MsgSharePeers`.
    /// Mirrors the `amount` carried inside pallas's
    /// `peersharing::State::Busy(amount)`.
    public var inboundPeerSharingRequest: UInt8?

    /// The most recent `RefuseReason` carried by an inbound
    /// `MsgRefuse(reason)` during handshake. Set by the apply layer just
    /// before transitioning the handshake state machine; consumed by
    /// `HandshakeBehavior` to construct a typed `HandshakeRefusedError`
    /// rather than a generic sentinel.
    public var lastHandshakeRefusal: RefuseReason?

    /// Amount in our outstanding `MsgShareRequest`, or `nil` if none is
    /// outstanding. A reply may not be longer than this.
    public internal(set) var peerSharingRequested: UInt8? = nil

    /// Amount in the peer's `MsgShareRequest` that we still have to answer, or
    /// `nil` if no reply is due. The peer must wait for the reply before it
    /// sends another request.
    public internal(set) var shareReplyDue: UInt8? = nil

    /// `true` once the peer has ended its side of peer sharing. It may not send
    /// anything more there on this connection.
    public internal(set) var peerEndedSharing: Bool = false

    /// Number that the governor gave to the current connection. Commands made
    /// for an earlier connection to the same peer are recognised by it.
    public internal(set) var connectionID: UInt64 = 0

    /// `true` from the moment the governor asks for the connection to be
    /// closed until the interface reports the close. Events of the connection
    /// are ignored and no new dial is made in this time.
    public internal(set) var awaitingClose: Bool = false

    /// `true` once the peer has answered a keep-alive on this connection.
    public internal(set) var hasAnsweredKeepAlive: Bool = false

    /// When the outstanding request of each protocol was sent; `nil` if no
    /// answer is outstanding.
    public internal(set) var handshakeSentAt: ContinuousClock.Instant? = nil
    public internal(set) var keepAliveSentAt: ContinuousClock.Instant? = nil
    public internal(set) var peerSharingSentAt: ContinuousClock.Instant? = nil

    /// Failed connections since the peer last answered a keep-alive. Sets the
    /// delay before the next attempt. Unlike `errorCount` it never leads to a
    /// ban, because a dial also fails when our own network is down.
    public internal(set) var failureCount: UInt32 = 0

    /// A cold peer is not promoted before this time.
    public internal(set) var retryAfter: ContinuousClock.Instant? = nil

    // MARK: - Init

    public init(
        connection:        ConnectionState  = .new,
        promotion:         PromotionTag     = .cold,
        negotiatedVersion: NegotiatedVersion? = nil,
        handshake:         HandshakeState   = .start,
        keepAlive:         KeepAliveState   = .idle,
        peerSharing:       PeerSharingState = .idle,
        chainSync:         ChainSyncState   = .idle,
        blockFetch:        BlockFetchState  = .idle,
        txSubmission:      TxSubmission2State = .initial,
        violation:         Bool   = false,
        errorCount:        UInt32 = 0,
        lastSeen:          Date?  = nil,
        peerSharingResponse: [PeerAddress]? = nil,
        keepAliveNextCookie: UInt16 = 0,
        keepAliveCookieInFlight: UInt16? = nil,
        inboundPeerSharingRequest: UInt8? = nil,
        lastHandshakeRefusal: RefuseReason? = nil
    ) {
        self.connection                = connection
        self.promotion                 = promotion
        self.negotiatedVersion         = negotiatedVersion
        self.handshake                 = handshake
        self.keepAlive                 = keepAlive
        self.peerSharing               = peerSharing
        self.chainSync                 = chainSync
        self.blockFetch                = blockFetch
        self.txSubmission              = txSubmission
        self.violation                 = violation
        self.errorCount                = errorCount
        self.lastSeen                  = lastSeen
        self.peerSharingResponse       = peerSharingResponse
        self.keepAliveNextCookie       = keepAliveNextCookie
        self.keepAliveCookieInFlight   = keepAliveCookieInFlight
        self.inboundPeerSharingRequest = inboundPeerSharingRequest
        self.lastHandshakeRefusal      = lastHandshakeRefusal
    }
}

// MARK: - Reset

extension PeerState {
    /// Reinitialise transient per-connection state for a reconnect attempt.
    /// Preserves `promotion`, `errorCount`, `violation`, `failureCount`,
    /// `retryAfter` and `lastSeen` so reputation persists across connection cycles. The caller is
    /// responsible for setting `connection` (typically to `.disconnected`
    /// or `.new`).
    public mutating func resetForReconnect() {
        handshake                 = .start
        keepAlive                 = .idle
        peerSharing               = .idle
        chainSync                 = .idle
        blockFetch                = .idle
        txSubmission              = .initial
        negotiatedVersion         = nil
        peerSharingResponse       = nil
        keepAliveNextCookie       = 0
        keepAliveCookieInFlight   = nil
        inboundPeerSharingRequest = nil
        lastHandshakeRefusal      = nil
        peerSharingRequested      = nil
        shareReplyDue             = nil
        peerEndedSharing          = false
        awaitingClose             = false
        hasAnsweredKeepAlive      = false
        handshakeSentAt           = nil
        keepAliveSentAt           = nil
        peerSharingSentAt         = nil
    }
}

// MARK: - Convenience predicates

extension PeerState {
    /// `true` when the handshake has completed and mini-protocols may run.
    public var isInitialized: Bool {
        if case .initialized = connection { return true }
        return false
    }

    /// `true` while messages may be exchanged with the peer: the connection is
    /// open, is not about to be closed, and the peer is warm or hot.
    var isServed: Bool {
        guard !awaitingClose, promotion == .warm || promotion == .hot else { return false }
        switch connection {
        case .connected, .initialized: return true
        case .new, .connecting, .disconnected, .errored: return false
        }
    }

    /// `true` when the negotiated NtN version data carried `peerSharing == 1`,
    /// per §3.11.5.
    public var supportsPeerSharing: Bool {
        guard let neg = negotiatedVersion else { return false }
        guard neg.version >= NodeToNodeVersion.v14 else { return false }
        if case .nodeToNode(_, _, let flag, _) = neg.versionData, flag == 1 {
            return true
        }
        return false
    }
}
