import Dispatch
import NIOCore

extension MuxSDU {
    /// The largest payload put in one outbound segment.
    static let maxOutboundPayload = 12_288

    /// Split a message into segments, in order. An empty message gives none.
    static func segments(
        of message: ByteBuffer,
        protocolID: UInt16,
        timestamp: UInt32 = MuxSDU.currentTimestamp()
    ) -> [MuxSDU] {
        var rest = message
        var segments: [MuxSDU] = []
        while let payload = rest.readSlice(length: min(rest.readableBytes, maxOutboundPayload)),
            payload.readableBytes > 0
        {
            segments.append(MuxSDU(timestamp: timestamp, protocolID: protocolID, payload: payload))
        }
        return segments
    }

    /// Lower 32 bits of the monotonic clock in microseconds.
    static func currentTimestamp() -> UInt32 {
        UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1000)
    }
}

extension Channel {
    /// Write one mini-protocol message as as many segments as it needs.
    ///
    /// - Parameter protocolID: The wire field, with the mode bit if this side
    ///   is the responder.
    /// - Returns: A future that completes when the last segment was written.
    func writeMessage(_ message: ByteBuffer, protocolID: UInt16) -> EventLoopFuture<Void> {
        var segments = MuxSDU.segments(of: message, protocolID: protocolID)
        guard let last = segments.popLast() else { return eventLoop.makeSucceededVoidFuture() }
        for segment in segments { write(segment, promise: nil) }
        return writeAndFlush(last)
    }
}
