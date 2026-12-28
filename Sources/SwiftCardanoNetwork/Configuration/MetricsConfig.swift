/// How the library reports metrics.
///
/// Metrics are process-wide: the values of the last connection that was opened
/// with something other than the defaults, or of `CardanoMetrics.configure(_:)`,
/// apply to all connections.
public struct MetricsConfig: Codable, Sendable, Equatable {
    /// Whether to emit metrics at all
    public var enabled: Bool = true
    /// Prefix for all metric names, without the underscore that follows it
    public var namePrefix: String = "cardano_network"
    /// Extra dimensions added to every metric emission
    public var globalDimensions: [String: String] = [:]

    public init() {}
}
