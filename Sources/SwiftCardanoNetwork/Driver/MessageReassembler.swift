import NIOCore

/// Joins mux segments of one mini-protocol and cuts them into messages.
///
/// A message may span many segments, and one segment may hold several messages.
/// The codec runs once per message, on exactly the bytes of that message.
struct MessageReassembler<Codec: ProtocolCodec>: Sendable {
    private let codec: Codec
    private var buffer = ByteBuffer()
    private var scanner = CBORItemScanner()

    init(codec: Codec) {
        self.codec = codec
    }

    /// Whether bytes were received that do not belong to a returned message.
    var hasUnreadBytes: Bool { buffer.readableBytes > 0 }

    mutating func append(_ payload: ByteBuffer) {
        if buffer.readableBytes == 0 {
            buffer = payload
        } else {
            buffer.writeImmutableBuffer(payload)
        }
    }

    /// Take the next complete message, or return `nil` if more bytes are needed.
    ///
    /// - Parameter limit: The largest message accepted, in bytes. An unfinished
    ///   message fails as soon as the bytes held reach the limit, or it announces
    ///   a string that goes beyond it.
    /// - Throws: `MessageTooLargeError`, `CBORError`, or the codec's error.
    mutating func next(limit: Int? = nil) throws -> Codec.Message? {
        guard buffer.readableBytes > 0 else { return nil }
        guard let length = try scanner.scan(buffer) else {
            if let limit, buffer.readableBytes >= limit || scanner.minimumLength > limit {
                throw MessageTooLargeError(limit: limit)
            }
            return nil
        }
        // Only this message counts: the rest of the buffer is the next one.
        if let limit, length > limit { throw MessageTooLargeError(limit: limit) }
        guard var message = buffer.readSlice(length: length) else { return nil }
        scanner = CBORItemScanner()
        // Let go of the storage when nothing is left in it.
        if buffer.readableBytes == 0 { buffer = ByteBuffer() }
        return try codec.decode(&message)
    }
}

/// A message is larger than its protocol state allows.
struct MessageTooLargeError: Error, Sendable {
    let limit: Int
}
