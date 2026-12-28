/// Errors that can occur in the multiplexer layer.
///
/// Each of them makes the connection unusable: the channel is closed, and
/// open calls end with `ProtocolError.connectionClosed`.
public enum MuxError: Error, Sendable {
    case payloadTooLarge(protocolID: UInt16, length: Int, max: Int)
    case incompleteFrame
    /// The peer used a mini-protocol number that does not exist on this
    /// kind of connection.
    case unknownProtocol(UInt16)
    /// The peer sent a segment without a payload.
    case emptySegment(protocolID: UInt16)
    /// The peer sent a segment in a direction that nothing here serves, for
    /// example a request of its own to a client that runs no responder.
    case unexpectedDirection(protocolID: UInt16)
    /// The peer sent more than the reader of this mini-protocol took, and the
    /// unread bytes passed the limit. For blocks that were asked for: the reader
    /// got no time to run for `ReplyTimeLimits.blockFetchSeconds`.
    case inboundQueueFull(protocolID: UInt16, limit: Int)
}
