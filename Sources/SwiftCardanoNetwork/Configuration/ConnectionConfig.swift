import Logging

public struct ConnectionConfig: Codable, Sendable {
    /// Unix socket path for NtC connections, e.g. "/ipc/node.socket"
    public var socketPath: String?
    /// Host for NtN TCP connections
    public var host: String = "localhost"
    /// Port for NtN TCP connections
    public var port: Int = 3001
    /// Cardano network magic (mainnet: 764824073, preview: 2, preprod: 1)
    public var networkMagic: UInt32 = 764824073
    /// Seconds to wait for a connection before timing out. Must be above 0 and
    /// at most 86,400. The handshake has its own limit in `ReplyTimeLimits`.
    public var connectTimeoutSeconds: Double = 10.0
    /// Not used. `CardanoNode` connections never reconnect.
    @available(*, deprecated, message: "Not used: CardanoNode connections never reconnect. For reconnect with backoff, use the OutboundGovernor (ConnectionBehaviorConfig).")
    public var maxReconnectAttempts: Int? = nil
    /// Not used. `CardanoNode` connections never reconnect.
    @available(*, deprecated, message: "Not used: CardanoNode connections never reconnect. For reconnect with backoff, use the OutboundGovernor (ConnectionBehaviorConfig).")
    public var reconnectBaseDelaySeconds: Double = 1.0
    /// Not used. `CardanoNode` connections never reconnect.
    @available(*, deprecated, message: "Not used: CardanoNode connections never reconnect. For reconnect with backoff, use the OutboundGovernor (ConnectionBehaviorConfig).")
    public var reconnectMaxDelaySeconds: Double = 60.0

    public init() {}
}
