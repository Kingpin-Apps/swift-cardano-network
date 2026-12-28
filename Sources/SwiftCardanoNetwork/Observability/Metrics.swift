import Metrics

/// Centralised metric name constants and factory helpers.
/// All metric names follow the Prometheus convention: `<namespace>_<subsystem>_<unit>`.
public enum CardanoMetrics {

    // MARK: - Counters

    public static let bytesReceivedTotal       = "cardano_network_bytes_received_total"
    public static let bytesSentTotal           = "cardano_network_bytes_sent_total"
    public static let connectionsTotal         = "cardano_network_connections_total"
    public static let reconnectionsTotal       = "cardano_network_reconnections_total"
    public static let handshakeTotal           = "cardano_network_handshake_total"
    public static let blocksReceivedTotal      = "cardano_network_blocks_received_total"
    public static let rollbacksTotal           = "cardano_network_rollbacks_total"
    public static let txSubmissionsTotal       = "cardano_network_tx_submissions_total"
    public static let sduDecodeErrorsTotal     = "cardano_network_sdu_decode_errors_total"
    public static let agencyViolationsTotal    = "cardano_network_agency_violations_total"
    public static let peerSharingRequestsTotal = "cardano_network_peer_sharing_requests_total"
    public static let peerSharingPeersReceivedTotal = "cardano_network_peer_sharing_peers_received_total"
    public static let peerSharingResponderRequestsTotal = "cardano_network_peer_sharing_responder_requests_total"

    // Outbound governor counters
    public static let governorPeersPromotedTotal      = "cardano_network_governor_peers_promoted_total"
    public static let governorPeersBannedTotal        = "cardano_network_governor_peers_banned_total"
    public static let governorPeersDemotedTotal       = "cardano_network_governor_peers_demoted_total"
    public static let governorConnectionAttemptsTotal = "cardano_network_governor_connection_attempts_total"

    // MARK: - Gauges

    public static let governorPeersCold   = "cardano_network_governor_peers_cold"
    public static let governorPeersWarm   = "cardano_network_governor_peers_warm"
    public static let governorPeersHot    = "cardano_network_governor_peers_hot"
    public static let governorPeersBanned = "cardano_network_governor_peers_banned"

    // MARK: - Gauges (existing)

    public static let connectionsActive        = "cardano_network_connections_active"
    public static let chainTipSlot             = "cardano_network_chain_tip_slot"
    public static let chainTipBlock            = "cardano_network_chain_tip_block"
    public static let mempoolTxCount           = "cardano_network_mempool_tx_count"
    public static let mempoolCapacityBytes     = "cardano_network_mempool_capacity_bytes"

    // MARK: - Timers

    public static let handshakeDurationSeconds      = "cardano_network_handshake_duration_seconds"
    public static let blockFetchDurationSeconds     = "cardano_network_block_fetch_duration_seconds"
    public static let queryDurationSeconds          = "cardano_network_query_duration_seconds"
    public static let keepAliveRTTSeconds           = "cardano_network_keepalive_rtt_seconds"
    public static let txSubmissionDurationSeconds   = "cardano_network_tx_submission_duration_seconds"

    // MARK: - Dimension keys

    public enum Dimension {
        public static let network  = "network"   // "ntn" or "ntc"
        public static let result   = "result"    // "ok", "error", "accepted", "rejected"
        public static let `protocol` = "protocol"  // mini-protocol name
        public static let query    = "query"     // LocalStateQuery query name
        public static let transition = "transition" // "cold_to_warm", "warm_to_hot", etc.
        public static let reason   = "reason"    // "violation", "error_threshold", "manual"
    }
}

// MARK: - Convenience factory

extension CardanoMetrics {
    /// The active `MetricsConfig`. Process-wide, like the metrics system itself.
    private static let active = Locked(MetricsConfig())

    /// Apply the library's `MetricsConfig`.
    ///
    /// Applies to every metric recorded after this call, on all connections.
    public static func configure(_ config: MetricsConfig) {
        active.withLock { $0 = config }
    }

    /// Apply the metrics part of a connection's configuration.
    ///
    /// The `CardanoNode` factories call this on every connect. A configuration
    /// left at its defaults is ignored, so it never overwrites what the host
    /// app set up with ``configure(_:)``.
    static func configure(fromConnection config: MetricsConfig) {
        guard config != MetricsConfig() else { return }
        configure(config)
    }

    public static func counter(_ name: String, dimensions: [(String, String)] = []) -> Counter {
        let metric = identity(name, dimensions, config: active.withLock { $0 })
        return Counter(label: metric.label, dimensions: metric.dimensions, factory: metric.factory)
    }

    public static func gauge(_ name: String, dimensions: [(String, String)] = []) -> Gauge {
        let metric = identity(name, dimensions, config: active.withLock { $0 })
        return Gauge(label: metric.label, dimensions: metric.dimensions, factory: metric.factory)
    }

    public static func timer(_ name: String, dimensions: [(String, String)] = []) -> Metrics.Timer {
        let metric = identity(name, dimensions, config: active.withLock { $0 })
        return Metrics.Timer(label: metric.label, dimensions: metric.dimensions, factory: metric.factory)
    }

    /// The label, dimensions and backend that `config` gives a metric.
    static func identity(
        _ name: String, _ dimensions: [(String, String)], config: MetricsConfig
    ) -> (label: String, dimensions: [(String, String)], factory: any MetricsFactory) {
        guard config.enabled else { return (name, dimensions, NOOPMetricsHandler.instance) }

        let standardPrefix = "cardano_network_"
        let label = name.hasPrefix(standardPrefix) && !config.namePrefix.isEmpty
            ? "\(config.namePrefix)_\(name.dropFirst(standardPrefix.count))"
            : name
        // Sorted, so that a metric keeps one identity.
        let extra = config.globalDimensions.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        return (label, dimensions + extra, MetricsSystem.factory)
    }
}
