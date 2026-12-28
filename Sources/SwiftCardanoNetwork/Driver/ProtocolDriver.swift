import Logging
import Metrics
import NIOCore

/// Generic state-machine runner for a single Ouroboros mini-protocol.
///
/// Each call to `send(_:)` enforces that the local side holds agency; each call
/// to `receive()` enforces that the remote holds agency. Violations throw
/// `ProtocolError.agencyViolation` or `ProtocolError.unexpectedReceive`.
///
/// `limits` bounds what the remote can make the driver hold or wait for. When a
/// limit is passed the driver closes the channel, because the rest of the
/// message can no longer be told apart from the next one.
///
/// The driver is an `actor` so that all state mutations are serialised without
/// external locking. The `AsyncStream.AsyncIterator` is wrapped in a class so
/// that the actor can `await` on it without violating Swift 6's restriction on
/// calling `mutating async` functions on actor-isolated value-type properties.
public actor ProtocolDriver<Codec: ProtocolCodec> {
    private let channel: Channel
    private let codec: Codec
    private let protocolID: UInt16
    private let protocolName: String
    private let logger: Logger

    private(set) public var state: any ProtocolState
    private let inboundIterator: SDUIteratorBox
    private let limits: ProtocolLimits
    private let inboundStatus: InboundStatus
    /// Received bytes that are not a complete message yet, or belong to messages
    /// that were not asked for yet: the mux may put several in one segment.
    private var reassembler: MessageReassembler<Codec>

    public init(
        channel: Channel,
        codec: Codec,
        protocolID: UInt16,
        initialState: any ProtocolState,
        inboundStream: AsyncStream<MuxSDU>,
        protocolName: String,
        logger: Logger,
        limits: ProtocolLimits = .none
    ) {
        self.init(
            channel: channel, codec: codec, protocolID: protocolID, initialState: initialState,
            inboundStream: inboundStream, protocolName: protocolName, logger: logger, limits: limits,
            inboundStatus: InboundStatus())
    }

    /// - Parameter inboundStatus: What time limits need to know about `inboundStream`.
    init(
        channel: Channel,
        codec: Codec,
        protocolID: UInt16,
        initialState: any ProtocolState,
        inboundStream: AsyncStream<MuxSDU>,
        protocolName: String,
        logger: Logger,
        limits: ProtocolLimits,
        inboundStatus: InboundStatus
    ) {
        self.channel = channel
        self.codec = codec
        self.protocolID = protocolID
        self.state = initialState
        self.inboundIterator = SDUIteratorBox(stream: inboundStream)
        self.protocolName = protocolName
        self.logger = logger
        self.limits = limits
        self.inboundStatus = inboundStatus
        self.reassembler = MessageReassembler(codec: codec)
    }

    // MARK: - Send

    /// Send `message` to the remote. Throws if the local side does not hold agency.
    ///
    /// A message that is larger than one mux segment is split. If the task is
    /// cancelled while the remote does not take the data, the channel is closed
    /// after a short time: a message sent in part cannot be taken back.
    public func send(
        _ message: Codec.Message,
        transition: @Sendable (any ProtocolState) throws -> any ProtocolState
    ) async throws {
        guard state.agency == .client else {
            let err = ProtocolError.agencyViolation(
                protocol: protocolName,
                state: String(describing: state),
                agency: state.agency
            )
            logger.error(
                "Agency violation on send",
                metadata: [
                    "protocol": "\(protocolName)",
                    "state": "\(state)",
                    "agency": "\(state.agency)",
                ])
            CardanoMetrics
                .counter(
                    CardanoMetrics.agencyViolationsTotal, dimensions: [("protocol", protocolName)]
                )
                .increment()
            throw err
        }

        // Check the transition first, so that nothing is sent when it is refused.
        let next = try transition(state)
        let payload = try codec.encode(message, allocator: channel.allocator)

        let watch = ChannelWatch(channel: channel, seconds: limits.sendSeconds)
        defer { watch.done() }
        do {
            try await withTaskCancellationHandler {
                try await channel.writeMessage(payload, protocolID: protocolID).get()
            } onCancel: {
                watch.cancelled()
            }
        } catch {
            if watch.hasExpired {
                throw ProtocolError.timeout(
                    protocol: protocolName, state: String(describing: state),
                    seconds: limits.sendSeconds ?? 0)
            }
            try Task.checkCancellation()
            throw channel.isActive ? error : ProtocolError.connectionClosed
        }

        logger.trace(
            "State machine transition (send)",
            metadata: [
                "protocol": "\(protocolName)",
                "from": "\(state)",
                "to": "\(next)",
                "message": "\(message)",
            ])
        state = next
    }

    // MARK: - Receive

    /// Whether the remote sent data that no `receive` has returned yet.
    var hasUnreadBytes: Bool { reassembler.hasUnreadBytes }

    /// Close the channel if the limits ask for it when the remote breaks the protocol.
    func closeOnViolation() {
        if limits.closesOnViolation { channel.close(promise: nil) }
    }

    /// Wait for the next message from the remote. Throws if the local side holds agency.
    public func receive(
        transition: @Sendable (Codec.Message, any ProtocolState) throws -> any ProtocolState
    ) async throws -> Codec.Message {
        guard state.agency == .server else {
            throw ProtocolError.unexpectedReceive(
                protocol: protocolName,
                state: String(describing: state)
            )
        }

        let watch = ChannelWatch(
            channel: channel, seconds: limits.receiveSeconds(state), status: inboundStatus)
        defer { watch.done() }

        let message: Codec.Message
        let next: any ProtocolState
        do {
            message = try await nextMessage(watch: watch)
            next = try transition(message, state)
        } catch let error as MessageTooLargeError {
            channel.close(promise: nil)
            throw ProtocolError.messageTooLarge(
                protocol: protocolName, state: String(describing: state), limit: error.limit)
        } catch {
            if !(error is CancellationError) { closeOnViolation() }
            throw error
        }

        logger.trace(
            "State machine transition (receive)",
            metadata: [
                "protocol": "\(protocolName)",
                "from": "\(state)",
                "to": "\(next)",
                "message": "\(message)",
            ])
        state = next
        return message
    }

    /// Join segments until a message is complete.
    ///
    /// Large blocks (e.g. Conway) are segmented across multiple SDU frames
    /// by the Ouroboros mux layer and must be reassembled here.
    private func nextMessage(watch: ChannelWatch) async throws -> Codec.Message {
        let limit = limits.maxMessageBytes(state)
        while true {
            // Checked for each segment, so that a backlog does not hold up
            // a cancelled call.
            try Task.checkCancellation()
            if let message = try reassembler.next(limit: limit) { return message }
            guard let sdu = await inboundIterator.next() else {
                try Task.checkCancellation()
                if watch.hasExpired {
                    throw ProtocolError.timeout(
                        protocol: protocolName, state: String(describing: state),
                        seconds: limits.receiveSeconds(state) ?? 0)
                }
                throw ProtocolError.connectionClosed
            }
            reassembler.append(sdu.payload)
        }
    }
}

// MARK: - Iterator box

/// Wraps `AsyncStream<MuxSDU>.AsyncIterator` in a reference type so that Swift 6
/// actors can `await` on it without hitting the "cannot call mutating async function
/// on actor-isolated value-type property" restriction.
private final class SDUIteratorBox: @unchecked Sendable {
    private var iterator: AsyncStream<MuxSDU>.AsyncIterator

    init(stream: AsyncStream<MuxSDU>) {
        self.iterator = stream.makeAsyncIterator()
    }

    func next() async -> MuxSDU? {
        await iterator.next()
    }
}
