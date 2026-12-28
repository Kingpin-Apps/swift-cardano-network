/// Which party may send the next message in an Ouroboros mini-protocol.
public enum Agency: Sendable {
    /// The client (initiator) sends next.
    case client
    /// The server (responder) sends next.
    case server
    /// Terminal state — no further messages are expected.
    case nobody
}

/// Every mini-protocol state must declare who holds agency.
public protocol ProtocolState: Sendable {
    var agency: Agency { get }
}

/// Errors raised by the protocol driver when the agency rules are violated or
/// when the connection terminates unexpectedly.
public enum ProtocolError: Error, Sendable {
    /// Local code attempted to send a message while the remote side held agency.
    case agencyViolation(protocol: String, state: String, agency: Agency)
    /// Local code attempted to receive a message while the local side held agency.
    case unexpectedReceive(protocol: String, state: String)
    /// The inbound stream ended before the protocol reached a terminal state.
    case connectionClosed
    /// The remote sent a message that is not valid in the current state.
    case invalidTransition(protocol: String, state: String, message: String)
    /// A message is larger than the protocol state allows. The connection was closed.
    case messageTooLarge(protocol: String, state: String, limit: Int)
    /// The remote did not answer, or did not read what was sent, within the
    /// time limit. The connection was closed.
    case timeout(protocol: String, state: String, seconds: Double)
    /// An earlier call on this protocol was cancelled or timed out, and the
    /// remote still owes its reply. Replies carry no id, so a new request now
    /// could get the wrong one. Try again once the reply has arrived, or open
    /// a new connection.
    case replyPending(protocol: String)
    /// An earlier exchange on this protocol failed part-way, so its state is
    /// unknown. Open a new connection to use the protocol again.
    case protocolFailed(protocol: String, reason: String)
}
