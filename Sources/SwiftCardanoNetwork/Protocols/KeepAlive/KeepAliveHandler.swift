import NIOCore
import Logging

/// Runs the KeepAlive mini-protocol (NtN only, protocol ID 8) on a background loop.
///
/// `KeepAliveHandler` sends periodic probes to detect dead NtN connections.
/// If the peer does not respond within `timeoutSeconds`, `run()` throws
/// `KeepAliveError.timeout`. Cancel the enclosing `Task` to stop cleanly.
///
/// ## Usage
///
/// ```swift
/// let handler = KeepAliveHandler(
///     channel: channel,
///     demux: demux,
///     intervalSeconds: 60,
///     timeoutSeconds: 10
/// )
///
/// // Run on a detached Task; cancel to stop
/// let task = Task {
///     try await handler.run()
/// }
/// // …later…
/// task.cancel()
/// ```
///
/// Round-trip times are recorded as `cardano_network_keepalive_rtt_seconds`.
public struct KeepAliveHandler: Sendable {

    private let channel: Channel
    private let demux: DemuxHandler
    private let intervalSeconds: Double
    private let timeoutSeconds: Double
    private let logger: Logger

    public init(
        channel: Channel,
        demux: DemuxHandler,
        intervalSeconds: Double = 60.0,
        timeoutSeconds: Double = 10.0,
        logger: Logger = LoggerFactory.logger(subsystem: "keepalive")
    ) {
        self.channel = channel
        self.demux = demux
        self.intervalSeconds = intervalSeconds
        self.timeoutSeconds = timeoutSeconds
        self.logger = logger
    }

    // MARK: - Public API

    /// Start the KeepAlive probe loop.
    ///
    /// Sends a `keepAlive` probe at once and then every `intervalSeconds`. Throws
    /// `KeepAliveError.timeout` if no response arrives within `timeoutSeconds`.
    /// Returns when the `Task` is cancelled (sends `done` before returning).
    public func run() async throws {
        let client = KeepAliveClient(channel: channel, demux: demux, logger: logger)

        logger.debug("KeepAlive: loop started", metadata: [
            "intervalSeconds": "\(intervalSeconds)",
            "timeoutSeconds":  "\(timeoutSeconds)"
        ])

        do {
            while !Task.isCancelled {
                _ = try await client.probe(timeoutSeconds: timeoutSeconds, waitsForOwedReply: true)
                try await Task.sleep(nanoseconds: nanoseconds(fromSeconds: intervalSeconds))
            }
        } catch is CancellationError {
            // Fall through to send `done`.
        } catch {
            logger.error("KeepAlive: failed", metadata: ["error": "\(error)"])
            throw error
        }

        // Clean shutdown: send done (best effort; the channel may already be
        // closing). In a task of its own, because this one is cancelled.
        logger.debug("KeepAlive: sending done")
        await Task { await runWithin(seconds: 1) { await client.done() } }.value
    }
}
