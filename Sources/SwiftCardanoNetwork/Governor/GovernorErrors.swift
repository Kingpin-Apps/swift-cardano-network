/// Reported by an `Interface` when a peer sent bytes that break the protocol:
/// an undecodable message, an oversized segment, or a message that its side of
/// the protocol may not send.
///
/// The governor bans a peer for this error. Report plain I/O failures with
/// their own error instead, so that a bad network does not ban a good peer.
public struct PeerViolationError: Error, Sendable, CustomStringConvertible {
    public let underlying: any Error

    public init(_ underlying: any Error) {
        self.underlying = underlying
    }

    public var description: String { "protocol violation: \(underlying)" }
}

/// Reported when the peer starts a mini-protocol for which this library has
/// no responder.
///
/// An honest node does this on a connection that was negotiated as two-way, so
/// the governor ends the connection but does not hold it against such a peer.
public struct UnsupportedPeerProtocolError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The 15-bit mini-protocol number that the peer started.
    public let protocolID: UInt16

    public init(protocolID: UInt16) {
        self.protocolID = protocolID
    }

    public var description: String {
        "peer started mini-protocol \(protocolID), which has no responder here"
    }
}

/// Placed in `state.connection` when a peer did not answer in time.
public struct PeerTimeoutError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The answer that did not arrive.
    public enum Wait: String, Sendable {
        case handshake
        case keepAlive
        case peerSharing
    }

    public let wait: Wait

    public init(_ wait: Wait) {
        self.wait = wait
    }

    public var description: String { "no \(wait.rawValue) reply in time" }
}

/// Placed in `state.connection` when the peer accepted a version that was not
/// proposed, or answered with version data for another network.
public enum HandshakeMismatchError: Error, Sendable, Equatable, CustomStringConvertible {
    case versionNotProposed(UInt16)
    case wrongNetwork(expected: UInt32, received: UInt32?)

    public var description: String {
        switch self {
        case .versionNotProposed(let version):
            return "peer accepted version \(version), which was not proposed"
        case .wrongNetwork(let expected, let received):
            return "peer is on network \(received.map(String.init) ?? "unknown"), expected \(expected)"
        }
    }
}

/// How long the governor waits for a peer's answer before it drops the
/// connection.
///
/// The limits are checked on each `OutboundGovernor.housekeeping()` call, so a
/// silent peer is dropped on the first call after its limit.
public struct GovernorTimeouts: Sendable, Equatable {
    /// Wait for the answer to `MsgProposeVersions`.
    public var handshake: Duration
    /// Wait for the answer to `MsgKeepAlive`.
    public var keepAliveReply: Duration
    /// Wait for the answer to `MsgShareRequest`.
    public var peerSharingReply: Duration

    public init(
        handshake: Duration = .seconds(10),
        keepAliveReply: Duration = .seconds(60),
        peerSharingReply: Duration = .seconds(60)
    ) {
        self.handshake = handshake
        self.keepAliveReply = keepAliveReply
        self.peerSharingReply = peerSharingReply
    }
}
