import Foundation
import Logging
import NIOCore

/// Routes inbound `MuxSDU` frames to per-protocol `AsyncStream` consumers.
///
/// `register(protocolID:)` may be called at any time — including after the
/// channel is active — because each protocol client creates its driver lazily
/// on first use.  A lock serialises all reads and writes to the
/// registrations so concurrent calls from the Swift concurrency
/// executor and the NIO event-loop thread cannot race.
///
/// The handler closes the channel when the peer breaks the multiplexer's rules:
/// a framing error, an unknown protocol number, a segment in a direction that
/// nothing here serves, or more unread data than a protocol's queue may hold.
/// Every stream ends when the channel closes, whatever the reason.
///
/// While `BlockFetchClient` downloads faster than it can read, the handler stops
/// reading the socket instead. Nothing arrives for the other protocols meanwhile, and
/// time limits for replies stand still. The client reads without waiting for
/// the app, so this ends as soon as Swift concurrency has a thread for it. When it
/// has none for `ReplyTimeLimits.blockFetchSeconds`, the connection is closed.
public final class DemuxHandler: ChannelDuplexHandler, @unchecked Sendable {
    public typealias InboundIn = MuxSDU
    public typealias InboundOut = Never
    public typealias OutboundIn = MuxSDU
    public typealias OutboundOut = MuxSDU

    /// Which side of a mini-protocol this end of the connection plays.
    public enum Role: Sendable, Hashable {
        /// We send the requests, and read segments that carry the mode bit.
        case initiator
        /// We answer requests, and read segments without the mode bit.
        case responder
    }

    private struct Key: Hashable {
        let protocolID: UInt16
        let role: Role
    }

    private struct State {
        var queues: [Key: InboundQueue] = [:]
        var sessions: [Key: AnyObject] = [:]
        var companions: [Key: AnyObject] = [:]
        var isClosed = false
        /// Protocols whose dropped segments were logged already.
        var loggedDrops: Set<Key> = []
    }

    private let state = Locked(State())
    private let logger: Logger
    private let role: Role
    private let knownProtocols: Set<UInt16>
    private let gate: ReadGate

    /// Supplies the queue, message and time limits of this connection.
    let config: ProtocolConfig

    /// - Parameters:
    ///   - role: The side that `register(protocolID:)` registers by default.
    ///   - config: Supplies the limits for this connection's protocols.
    ///   - knownProtocols: The protocol numbers that the peer may use. Any
    ///     other number, unless registered, ends the connection. Defaults to
    ///     every protocol of this library.
    public init(
        logger: Logger,
        role: Role = .initiator,
        config: ProtocolConfig = ProtocolConfig(),
        knownProtocols: Set<UInt16>? = nil
    ) {
        self.logger = logger
        self.role = role
        self.config = config
        self.gate = ReadGate(maxPauseSeconds: config.replyTimeLimits.blockFetchSeconds)
        self.knownProtocols = knownProtocols
            ?? MuxSDU.ProtocolID.nodeToNode.union(MuxSDU.ProtocolID.nodeToClient)
    }

    // MARK: - Registration

    /// Register interest in a mini-protocol. Returns an `AsyncStream` that yields
    /// each inbound `MuxSDU` destined for `protocolID`.
    ///
    /// Safe to call before or after the channel becomes active. After the
    /// channel closed, the returned stream has already ended. Registering a
    /// protocol again ends the stream of the earlier registration.
    ///
    /// - Parameter role: The side we play in this protocol. Defaults to the
    ///   handler's own role.
    public func register(protocolID: UInt16, as role: Role? = nil) -> AsyncStream<MuxSDU> {
        registerQueue(protocolID: protocolID, as: role).stream
    }

    /// Like `register(protocolID:as:)`, with what a time limit needs to know.
    func registerWithStatus(protocolID: UInt16) -> (stream: AsyncStream<MuxSDU>, status: InboundStatus) {
        let queue = registerQueue(protocolID: protocolID, as: nil)
        return (queue.stream, status(of: queue))
    }

    /// Whether the socket is not read until a queue has room again.
    var isReadingPaused: Bool { gate.isClosed }

    private func status(of queue: InboundQueue) -> InboundStatus {
        InboundStatus(
            hasUnreadData: { queue.hasUnreadData },
            isReadingPaused: { [gate] in gate.isClosed },
            readingResumedAt: { [gate] in gate.resumedAt })
    }

    private func registerQueue(protocolID: UInt16, as role: Role?) -> InboundQueue {
        let queue = InboundQueue(maxBytes: config.inboundQueueLimits.maxBytes(protocolID: protocolID))
        let key = Key(protocolID: protocolID, role: role ?? self.role)
        let ended = state.withLock { state -> InboundQueue? in
            if state.isClosed { return queue }
            return state.queues.updateValue(queue, forKey: key)
        }
        ended?.finish()
        return queue
    }

    /// The one session of a mini-protocol on this connection, made on first use.
    ///
    /// Clients are values that anyone can create several times for a channel.
    /// Keeping the session here makes them share the protocol's state.
    func session<Codec: ProtocolCodec, Idle: ProtocolState & Equatable>(
        protocolID: UInt16,
        channel: Channel,
        codec: Codec,
        idle: Idle,
        protocolName: String,
        logger: Logger
    ) -> ProtocolSession<Codec> {
        let key = Key(protocolID: protocolID, role: role)
        if let existing = state.withLock({ $0.sessions[key] }) as? ProtocolSession<Codec> {
            return existing
        }
        // Only BlockFetch gets many messages for one request.
        let pauses = protocolID == MuxSDU.ProtocolID.blockFetch
        let queue = InboundQueue(
            maxBytes: config.inboundQueueLimits.maxBytes(protocolID: protocolID),
            gate: pauses ? gate : nil)
        let made = ProtocolSession(
            driver: ProtocolDriver(
                channel: channel, codec: codec, protocolID: protocolID, initialState: idle,
                inboundStream: queue.stream, protocolName: protocolName, logger: logger,
                limits: .limits(protocolID: protocolID, config: config),
                inboundStatus: status(of: queue)),
            protocolName: protocolName,
            isIdle: { $0 as? Idle == idle || $0.agency == .nobody },
            queue: queue,
            inboundStatus: status(of: queue))
        // Another caller may have been faster: then its session counts.
        let (session, ended) = state.withLock { state -> (ProtocolSession<Codec>, InboundQueue?) in
            if let existing = state.sessions[key] as? ProtocolSession<Codec> { return (existing, queue) }
            if state.isClosed { return (made, queue) }
            state.sessions[key] = made
            gate.attach(channel)
            return (made, state.queues.updateValue(queue, forKey: key))
        }
        ended?.finish()
        return session
    }

    /// An object that the clients of one mini-protocol share on this connection,
    /// next to their session.
    func companion<Object: AnyObject & Sendable>(
        protocolID: UInt16, make: () -> Object
    ) -> Object {
        let key = Key(protocolID: protocolID, role: role)
        let made = make()
        return state.withLock { state in
            if let existing = state.companions[key] as? Object { return existing }
            if !state.isClosed { state.companions[key] = made }
            return made
        }
    }

    // MARK: - Channel handler

    public func read(context: ChannelHandlerContext) {
        // The queue that closed the gate asks for a read when it has room.
        if !gate.isClosed { context.read() }
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let sdu = unwrapInboundIn(data)
        let key = Key(
            protocolID: sdu.miniProtocolID, role: sdu.isResponder ? .initiator : .responder)

        let (queue, isClosed) = state.withLock { ($0.queues[key], $0.isClosed) }
        // The decoder may still hand over segments that it had already read.
        guard !isClosed else { return }

        guard let queue else {
            guard knownProtocols.contains(key.protocolID) else {
                return fail(MuxError.unknownProtocol(key.protocolID), context: context)
            }
            guard key.role == role else {
                return fail(MuxError.unexpectedDirection(protocolID: key.protocolID), context: context)
            }
            // Nobody asked for anything on this protocol yet.
            if state.withLock({ $0.loggedDrops.insert(key).inserted }) {
                logger.warning(
                    "Dropping data of a protocol that was not started",
                    metadata: ["protocolID": "\(key.protocolID)"])
            }
            return
        }
        guard queue.push(sdu) else {
            let limit = config.inboundQueueLimits.maxBytes(protocolID: key.protocolID) ?? 0
            return fail(
                MuxError.inboundQueueFull(protocolID: key.protocolID, limit: limit), context: context)
        }
    }

    public func channelInactive(context: ChannelHandlerContext) {
        endAllStreams()
        context.fireChannelInactive()
    }

    public func handlerRemoved(context: ChannelHandlerContext) {
        endAllStreams()
    }

    public func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error, context: context)
    }

    // MARK: - Private

    /// Nothing more can be received after an error: end the waiting calls and
    /// close the channel, and log only the first error.
    private func fail(_ error: Error, context: ChannelHandlerContext) {
        if endAllStreams() {
            logger.error("Connection failed; closing", metadata: ["error": "\(error)"])
        }
        context.fireErrorCaught(error)
        context.close(promise: nil)
    }

    /// Returns `false` if the streams had been ended before.
    @discardableResult
    private func endAllStreams() -> Bool {
        // Signal outside the lock, so that readers cannot re-enter it.
        let queues = state.withLock { state -> [InboundQueue]? in
            guard !state.isClosed else { return nil }
            state.isClosed = true
            state.sessions.removeAll()
            state.companions.removeAll()
            gate.attach(nil)
            defer { state.queues.removeAll() }
            return Array(state.queues.values)
        }
        guard let queues else { return false }
        for queue in queues { queue.finish() }
        return true
    }
}
