/// Configuration for `ConnectionBehavior`. Currently empty — kept as a struct
/// to mirror pallas's API and leave room for future tunables (per-peer dial
/// retry, reconnect backoff, etc.).
public struct ConnectionBehaviorConfig: Sendable {
    public init() {}
}

/// Sub-behavior that drives TCP connect/disconnect commands based on the
/// governor's promotion + connection state. Mirrors `pallas-network2`'s
/// `ConnectionBehavior`.
///
/// ## Decision matrix
///
/// **`needsConnection`** fires when we should dial a peer:
/// connection is `.new` or `.disconnected` AND promotion is `.warm`/`.hot`,
/// and an earlier connection is not still being closed.
///
/// **`needsDisconnect`** fires when we should tear a connection down:
/// connection is `.errored`, OR connection is `.connecting`/`.connected`/
/// `.initialized` but promotion is `.cold`/`.banned`.
///
/// Both decisions are evaluated on every housekeeping tick. A disconnect is
/// also decided right after every other change of the peer (message, error,
/// manual ban or demotion), so that a banned peer is cut off at once.
public struct ConnectionBehavior: PeerVisitor {

    public var config: ConnectionBehaviorConfig

    /// Total `connect` commands emitted (lifetime). Useful for tests and
    /// observability — pallas uses an OpenTelemetry counter; we expose a
    /// plain integer so callers can wire whatever metric they prefer.
    public private(set) var connectionAttempts: Int = 0

    public init(config: ConnectionBehaviorConfig = .init()) {
        self.config = config
    }

    // MARK: - Predicates

    static func needsConnection(_ state: PeerState) -> Bool {
        if state.awaitingClose { return false }
        switch state.connection {
        case .connected, .connecting, .initialized, .errored:
            return false
        case .new, .disconnected:
            switch state.promotion {
            case .warm, .hot:    return true
            case .cold, .banned: return false
            }
        }
    }

    /// `true` until the handshake of a wanted connection is complete.
    static func isOpening(_ state: PeerState) -> Bool {
        guard !state.awaitingClose else { return false }
        switch state.connection {
        case .connecting, .connected: return true
        case .new, .initialized, .disconnected, .errored: return false
        }
    }

    static func needsDisconnect(_ state: PeerState) -> Bool {
        switch state.connection {
        case .errored:
            return true
        case .new, .disconnected:
            return false
        case .connecting, .connected, .initialized:
            switch state.promotion {
            case .cold, .banned: return true
            case .warm, .hot:    return false
            }
        }
    }

    // MARK: - PeerVisitor

    public mutating func housekeeping(
        _ pid: PeerID,
        _ state: inout PeerState,
        _ outbound: inout OutboundQueue
    ) {
        if Self.needsConnection(state) {
            state.connection = .connecting
            outbound.push(.connect(pid))
            connectionAttempts += 1
            CardanoMetrics
                .counter(CardanoMetrics.governorConnectionAttemptsTotal)
                .increment()
        }

        disconnectIfNeeded(pid, state, &outbound)
    }

    public mutating func connected(
        _ pid: PeerID,
        _ state: inout PeerState,
        _ outbound: inout OutboundQueue
    ) {
        disconnectIfNeeded(pid, state, &outbound)
    }

    public mutating func errored(
        _ pid: PeerID,
        _ state: inout PeerState,
        _ outbound: inout OutboundQueue
    ) {
        disconnectIfNeeded(pid, state, &outbound)
    }

    public mutating func inboundMessage(
        _ pid: PeerID,
        _ state: inout PeerState,
        _ outbound: inout OutboundQueue
    ) {
        disconnectIfNeeded(pid, state, &outbound)
    }

    public mutating func tagged(
        _ pid: PeerID,
        _ state: inout PeerState,
        _ outbound: inout OutboundQueue
    ) {
        disconnectIfNeeded(pid, state, &outbound)
    }

    private func disconnectIfNeeded(
        _ pid: PeerID,
        _ state: PeerState,
        _ outbound: inout OutboundQueue
    ) {
        if Self.needsDisconnect(state) {
            outbound.push(.disconnect(pid))
        }
    }
}
