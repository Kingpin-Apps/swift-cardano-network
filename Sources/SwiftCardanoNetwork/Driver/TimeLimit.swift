/// What this side knows about the data that a time limit waits for.
///
/// Limits are there for slow peers. A reply that has arrived, or that waits in
/// the socket while reading is paused, is late because this process is busy.
struct InboundStatus: Sendable {
    /// Whether data came in that the reader has not dealt with yet.
    var hasUnreadData: @Sendable () -> Bool = { false }
    /// Whether the connection does not read its socket at the moment.
    var isReadingPaused: @Sendable () -> Bool = { false }
    /// When such a pause ended for the last time.
    var readingResumedAt: @Sendable () -> ContinuousClock.Instant? = { nil }
}

/// Measures the time that a peer has to answer.
///
/// The limit starts again when a pause in reading ends. It is also extended when
/// it ends with data unread, but only `maxExtensions` times, so that a peer cannot
/// stretch it for ever by sending its answer in tiny pieces.
struct TimeLimit: Sendable {
    static let maxExtensions = 3

    let seconds: Double
    private var start = ContinuousClock.now
    private var extensions = 0

    init(seconds: Double) {
        self.seconds = seconds
    }

    /// Called when the time seems to be up. Returns how many seconds are left
    /// after all, or `nil` if the peer did not answer in time.
    mutating func secondsLeft(_ status: InboundStatus) -> Double? {
        let now = ContinuousClock.now
        if status.isReadingPaused() {
            start = now
            return seconds
        }
        if let resumed = status.readingResumedAt(), resumed > start {
            start = resumed
            let left = seconds - Double((now - resumed).nanoseconds) / 1_000_000_000
            if left > 0 { return left }
        }
        if status.hasUnreadData(), extensions < Self.maxExtensions {
            extensions += 1
            start = now
            return seconds
        }
        return nil
    }

    /// Sleep until a limit that starts now is over.
    static func sleep(seconds: Double, status: InboundStatus) async throws {
        var limit = TimeLimit(seconds: seconds)
        var next: Double? = seconds
        while let wait = next {
            try await Task.sleep(nanoseconds: nanoseconds(fromSeconds: wait))
            next = limit.secondsLeft(status)
        }
    }
}
