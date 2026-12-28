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
    private let state = Locked(State())

    /// - Parameter seconds: The time limit. `nil` or `0` sets none.
    init(channel: Channel, seconds: Double?) {
        self.channel = channel
        if let seconds, seconds > 0 { closeUnlessDone(within: seconds, expires: true) }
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
        closeUnlessDone(within: 1, expires: false)
    }

    private func closeUnlessDone(within seconds: Double, expires: Bool) {
        let timer = channel.eventLoop.scheduleTask(in: .fromSeconds(seconds)) { [channel, state] in
            let close = state.withLock { state in
                guard !state.isDone else { return false }
                if expires { state.hasExpired = true }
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
