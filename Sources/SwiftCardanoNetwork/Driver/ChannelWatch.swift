import NIOCore

/// Closes a channel when some work on it does not end in time.
///
/// Closing is the only way out: it fails pending writes and ends the streams
/// that readers wait on, and a message that was sent or received in part
/// leaves the protocol unusable anyway.
final class ChannelWatch: Sendable {
    private struct State {
        var isDone = false
        var hasExpired = false
        var timers: [Scheduled<Void>] = []
    }

    private let channel: Channel
    private let status: InboundStatus
    private let state = Locked(State())

    /// - Parameters:
    ///   - seconds: The time limit. `nil` or `0` sets none.
    ///   - status: Tells whether a delay is on this side; see `TimeLimit`.
    init(channel: Channel, seconds: Double?, status: InboundStatus = InboundStatus()) {
        self.channel = channel
        self.status = status
        if let seconds, seconds > 0 {
            closeUnlessDone(within: seconds, limit: TimeLimit(seconds: seconds))
        }
    }

    /// Whether the time limit passed and the channel was closed for it.
    var hasExpired: Bool { state.withLock { $0.hasExpired } }

    /// The work ended: nothing will be closed any more.
    func done() {
        let timers = state.withLock { state in
            state.isDone = true
            defer { state.timers = [] }
            return state.timers
        }
        for timer in timers { timer.cancel() }
    }

    /// The caller was cancelled: give the work a short time to end cleanly.
    func cancelled() {
        closeUnlessDone(within: 1, limit: nil)
    }

    private func closeUnlessDone(within seconds: Double, limit: TimeLimit?) {
        let timer = channel.eventLoop.scheduleTask(in: .fromSeconds(seconds)) { [self] in
            if var limit, let left = limit.secondsLeft(status) {
                return closeUnlessDone(within: left, limit: limit)
            }
            let close = state.withLock { state in
                guard !state.isDone else { return false }
                if limit != nil { state.hasExpired = true }
                return true
            }
            if close { channel.close(promise: nil) }
        }
        let isDone = state.withLock { state in
            if !state.isDone { state.timers.append(timer) }
            return state.isDone
        }
        if isDone { timer.cancel() }
    }
}
