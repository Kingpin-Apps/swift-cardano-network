import NIOCore

/// Segments received for one mini-protocol and not yet read, limited in size.
///
/// Read it through `stream`. A segment counts against the limit until the reader
/// takes it. The queue never drops data by itself: `push` reports that it is
/// full, and the caller then closes the connection.
final class InboundQueue: Sendable {

    /// Counted for each segment on top of its payload, so that many tiny
    /// segments cannot use far more memory than the limit says.
    static let segmentOverhead = 64

    private struct State {
        var segments = CircularBuffer<MuxSDU>()
        var queuedBytes = 0
        var finished = false
        var readers: [CheckedContinuation<MuxSDU?, Never>] = []
    }

    private let state = Locked(State())
    private let maxBytes: Int?

    init(maxBytes: Int?) {
        self.maxBytes = maxBytes
    }

    /// The segments in order. Like any `AsyncStream`, it ends when the reading
    /// task is cancelled.
    var stream: AsyncStream<MuxSDU> {
        AsyncStream(unfolding: { await self.next() }, onCancel: { self.finish(discardingQueued: true) })
    }

    /// Whether every segment that arrived was read.
    var isEmpty: Bool { state.withLock { $0.segments.isEmpty } }

    /// Add a segment. Returns `false` if it does not fit.
    func push(_ sdu: MuxSDU) -> Bool {
        let cost = Self.cost(sdu)
        let (fits, reader) = state.withLock { state -> (Bool, CheckedContinuation<MuxSDU?, Never>?) in
            if state.finished { return (true, nil) }
            if !state.readers.isEmpty { return (true, state.readers.removeFirst()) }
            if let maxBytes, state.queuedBytes + cost > maxBytes { return (false, nil) }
            state.segments.append(sdu)
            state.queuedBytes += cost
            return (true, nil)
        }
        reader?.resume(returning: sdu)
        return fits
    }

    /// End the stream. Segments that arrived before are still delivered,
    /// unless the reader is gone.
    func finish(discardingQueued: Bool = false) {
        let readers = state.withLock { state in
            state.finished = true
            if discardingQueued {
                state.segments = CircularBuffer()
                state.queuedBytes = 0
            }
            defer { state.readers = [] }
            return state.readers
        }
        for reader in readers { reader.resume(returning: nil) }
    }

    private func next() async -> MuxSDU? {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> MuxSDU?? in
                if let sdu = state.segments.popFirst() {
                    state.queuedBytes -= Self.cost(sdu)
                    return .some(sdu)
                }
                if state.finished { return .some(nil) }
                state.readers.append(continuation)
                return .none
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    private static func cost(_ sdu: MuxSDU) -> Int {
        sdu.payload.readableBytes + segmentOverhead
    }
}
