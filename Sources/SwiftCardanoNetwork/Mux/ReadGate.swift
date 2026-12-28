import NIOCore

/// Stops a connection from reading its socket while a queue is too full.
///
/// The peer then notices that its data is not taken, and waits. All protocols of
/// the connection share the socket, so none receives anything meanwhile. Not even
/// the end of the connection may be seen, because it comes after the data that
/// waits. So a pause that lasts longer than `maxPauseSeconds` closes the channel.
final class ReadGate: Sendable {

    private struct State {
        var holders: Set<ObjectIdentifier> = []
        var resumedAt: ContinuousClock.Instant?
        var channel: Channel?
        /// Counts the pauses, to tell a new one from the one that a timer watches.
        var pause = 0
    }

    /// The limit is measured in steps, so that it does not pass at once when the
    /// whole process was suspended.
    private static let steps = 4

    private let state = Locked(State())
    private let maxPauseSeconds: Double

    /// - Parameter maxPauseSeconds: `0` sets no limit.
    init(maxPauseSeconds: Double = 0) {
        self.maxPauseSeconds = maxPauseSeconds
    }

    var isClosed: Bool { state.withLock { !$0.holders.isEmpty } }

    /// When reading was resumed for the last time, if it ever was.
    var resumedAt: ContinuousClock.Instant? { state.withLock { $0.resumedAt } }

    /// Set the channel on which reading is resumed. `nil` when it was closed.
    func attach(_ channel: Channel?) {
        state.withLock { $0.channel = channel }
    }

    /// Stop reading. `error` is reported when the pause lasts too long.
    func hold(_ holder: AnyObject, error: any Error) {
        let (channel, pause) = state.withLock { state -> (Channel?, Int) in
            if state.holders.isEmpty { state.pause += 1 }
            let isNew = state.holders.isEmpty
            state.holders.insert(ObjectIdentifier(holder))
            return (isNew ? state.channel : nil, state.pause)
        }
        if let channel, maxPauseSeconds > 0 {
            watch(pause, on: channel, stepsLeft: Self.steps, error: error)
        }
    }

    private func watch(_ pause: Int, on channel: Channel, stepsLeft: Int, error: any Error) {
        channel.eventLoop.scheduleTask(in: .fromSeconds(maxPauseSeconds / Double(Self.steps))) { [weak self] in
            guard let self, state.withLock({ $0.pause == pause && !$0.holders.isEmpty }) else { return }
            if stepsLeft > 1 {
                watch(pause, on: channel, stepsLeft: stepsLeft - 1, error: error)
            } else {
                // `DemuxHandler` closes the channel for it.
                channel.pipeline.fireErrorCaught(error)
            }
        }
    }

    /// Returns what to call, outside any lock, to read again; `nil` if another
    /// queue is still too full.
    func release(_ holder: AnyObject) -> (@Sendable () -> Void)? {
        state.withLock { state -> (@Sendable () -> Void)? in
            guard state.holders.remove(ObjectIdentifier(holder)) != nil, state.holders.isEmpty
            else { return nil }
            state.resumedAt = .now
            // A read that is already under way is not disturbed by another one.
            guard let channel = state.channel else { return nil }
            return { channel.read() }
        }
    }
}
