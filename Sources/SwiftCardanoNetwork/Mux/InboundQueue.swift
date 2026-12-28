import NIOCore

/// Segments received for one mini-protocol and not yet read, limited in size.
///
/// Read it through `stream`. A segment counts against the limit until the reader
/// takes it. The queue never drops data by itself: `push` reports that it is
/// full, and the caller then closes the connection.
///
/// With a `gate`, data that this side asked for does not count as a flood: the
/// queue closes the gate when it is half full, and opens it again when it is down
/// to a quarter. What was on its way by then is still accepted.
final class InboundQueue: Sendable {

    /// Counted for each segment on top of its payload, so that many tiny
    /// segments cannot use far more memory than the limit says.
    static let segmentOverhead = 64

    private struct State {
        var segments = CircularBuffer<MuxSDU>()
        var queuedBytes = 0
        var finished = false
        var readers: [CheckedContinuation<MuxSDU?, Never>] = []
        /// An exchange is running, so the peer is meant to send.
        var isExpecting = false
        var isHoldingGate = false
        /// The reader took a segment and has not come back for the next one.
        var isReaderBusy = false
    }

    private let state = Locked(State())
    private let maxBytes: Int?
    private let gate: ReadGate?

    init(maxBytes: Int?, gate: ReadGate? = nil) {
        self.maxBytes = maxBytes
        self.gate = gate
    }

    /// The segments in order. Like any `AsyncStream`, it ends when the reading
    /// task is cancelled.
    var stream: AsyncStream<MuxSDU> {
        AsyncStream(unfolding: { await self.next() }, onCancel: { self.finish(discardingQueued: true) })
    }

    /// Whether every segment that arrived was read.
    var isEmpty: Bool { state.withLock { $0.segments.isEmpty } }

    /// Whether the reader still has work to do with segments that arrived.
    var hasUnreadData: Bool { state.withLock { !$0.segments.isEmpty || $0.isReaderBusy } }

    /// Say whether an exchange is running, in which the peer is meant to send.
    func setExpecting(_ expecting: Bool) {
        let resume = state.withLock { state in
            state.isExpecting = expecting
            state.isReaderBusy = false
            return expecting ? nil : openGate(&state)
        }
        resume?()
    }

    /// Add a segment. Returns `false` if it does not fit.
    func push(_ sdu: MuxSDU) -> Bool {
        let cost = Self.cost(sdu)
        let (fits, reader) = state.withLock { state -> (Bool, CheckedContinuation<MuxSDU?, Never>?) in
            if state.finished { return (true, nil) }
            if !state.readers.isEmpty {
                state.isReaderBusy = true
                return (true, state.readers.removeFirst())
            }
            let pausing = state.isExpecting ? gate : nil
            if let maxBytes, pausing == nil, state.queuedBytes + cost > maxBytes { return (false, nil) }
            state.segments.append(sdu)
            state.queuedBytes += cost
            if let pausing, let maxBytes, !state.isHoldingGate, state.queuedBytes >= maxBytes / 2 {
                state.isHoldingGate = true
                pausing.hold(
                    self, error: MuxError.inboundQueueFull(protocolID: sdu.miniProtocolID, limit: maxBytes))
            }
            return (true, nil)
        }
        reader?.resume(returning: sdu)
        return fits
    }

    /// End the stream. Segments that arrived before are still delivered,
    /// unless the reader is gone.
    func finish(discardingQueued: Bool = false) {
        let (readers, resume) = state.withLock { state in
            state.finished = true
            if discardingQueued {
                state.segments = CircularBuffer()
                state.queuedBytes = 0
            }
            defer { state.readers = [] }
            return (state.readers, openGate(&state))
        }
        resume?()
        for reader in readers { reader.resume(returning: nil) }
    }

    private func next() async -> MuxSDU? {
        await withCheckedContinuation { continuation in
            let (ready, resume) = state.withLock { state -> (MuxSDU??, (@Sendable () -> Void)?) in
                if let sdu = state.segments.popFirst() {
                    state.queuedBytes -= Self.cost(sdu)
                    state.isReaderBusy = true
                    let isLow = state.queuedBytes <= (maxBytes ?? 0) / 4
                    return (.some(sdu), isLow ? openGate(&state) : nil)
                }
                state.isReaderBusy = false
                if state.finished { return (.some(nil), nil) }
                state.readers.append(continuation)
                return (.none, nil)
            }
            resume?()
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// Returns what to call after the lock was released, if anything.
    private func openGate(_ state: inout State) -> (@Sendable () -> Void)? {
        guard state.isHoldingGate else { return nil }
        state.isHoldingGate = false
        return gate?.release(self)
    }

    private static func cost(_ sdu: MuxSDU) -> Int {
        sdu.payload.readableBytes + segmentOverhead
    }
}
