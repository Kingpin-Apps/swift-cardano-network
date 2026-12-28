import Dispatch
import Foundation
import Logging
import NIOCore
import NIOPosix

/// Limits that keep one slow peer from holding resources of a `NIOInterface`.
public struct NIOInterfaceLimits: Sendable, Equatable {
    /// Longest time for name resolution and the TCP dial.
    public var connectTimeout: Duration
    /// Longest time for one message to be written to the socket. A peer that
    /// stops reading is disconnected after this time.
    public var writeTimeout: Duration
    /// Most bytes that may wait to be written to one peer. A peer that passes
    /// this limit is disconnected.
    public var maxPendingWriteBytes: Int
    /// Most messages of one peer that may wait for the reader of `events`. A
    /// peer that passes this limit is disconnected. Reading from the peer
    /// already pauses when an eighth of this number waits.
    public var maxPendingMessages: Int
    /// Most dials that may run at the same time. Further dials wait.
    public var maxConcurrentDials: Int

    public init(
        connectTimeout: Duration = .seconds(10),
        writeTimeout: Duration = .seconds(10),
        maxPendingWriteBytes: Int = 1_048_576,
        maxPendingMessages: Int = 4_096,
        maxConcurrentDials: Int = 16
    ) {
        self.connectTimeout = connectTimeout
        self.writeTimeout = writeTimeout
        self.maxPendingWriteBytes = maxPendingWriteBytes
        self.maxPendingMessages = maxPendingMessages
        self.maxConcurrentDials = maxConcurrentDials
    }
}

/// Production `Interface` adapter for the `OutboundGovernor`, backed by
/// SwiftNIO. Maintains one TCP connection per peer and translates governor
/// commands (`connect`/`send`/`disconnect`) into wire-level operations.
///
/// `NIOInterface` does **not** perform handshake on its own — it just opens
/// the TCP connection, sets up the mux pipeline, and shuttles
/// `AnyMiniProtocolMessage` values between the governor and the wire.
/// The governor's `HandshakeBehavior` drives version negotiation by emitting
/// outbound `MsgProposeVersions` commands the same way it would with any
/// other interface.
///
/// `dispatch(_:)` never waits for the network. Each peer's writes are queued
/// on its own channel, and dials run in the background, so one slow peer does
/// not delay another. See `NIOInterfaceLimits` for the limits that end the
/// connection of a peer that does not keep up.
///
/// For each accepted `connect` command the event stream carries, in order: at
/// most one `connected`, then the peer's messages, then at most one `errored`,
/// and last exactly one `disconnected`. Nothing follows `disconnected`.
public final class NIOInterface: Interface, @unchecked Sendable {

    private let group: EventLoopGroup
    private let maxSDUSize: Int
    private let limits: NIOInterfaceLimits
    private let logger: Logger

    // Guards everything below, and is held while an event is yielded so that
    // the order of the stream matches the order of the state changes.
    private let lock = NSLock()
    private var connections: [PeerID: PeerConnection] = [:]
    private var waitingDials: [PeerConnection] = []
    private var runningDials = 0
    private var isClosed = false

    private let eventQueue: EventQueue
    public let events: AsyncStream<InterfaceEvent>

    /// - Parameters:
    ///   - group: NIO event-loop group. The interface does not own it; the
    ///     caller is responsible for shutting it down after `close()`.
    ///   - maxSDUSize: Maximum SDU payload size accepted from the wire and
    ///     used for outgoing segments. Defaults to `12_288` to match
    ///     `ProtocolConfig.ntnMaxSDUSize`.
    ///   - limits: Time and size limits for each peer's connection.
    ///   - logger: Optional structured log handle.
    public init(
        group: EventLoopGroup,
        maxSDUSize: Int = 12_288,
        limits: NIOInterfaceLimits = .init(),
        logger: Logger = LoggerFactory.logger(subsystem: "governor.nio")
    ) {
        self.group = group
        self.maxSDUSize = maxSDUSize
        self.limits = limits
        self.logger = logger

        // The stream takes each event from the queue only when it is asked for
        // one, so the interface knows how many messages of a peer still wait.
        let queue = EventQueue()
        self.eventQueue = queue
        self.events = AsyncStream(
            unfolding: { await queue.next() },
            onCancel: { queue.finish(discarding: true) }
        )
        queue.onMessageTaken = { [weak self] in self?.messageTaken(from: $0) }
    }

    /// Close every tracked connection and finish the public events stream.
    /// Safe to call multiple times.
    public func close() async {
        let channels = lock.withLock { () -> [Channel] in
            isClosed = true
            waitingDials.removeAll()
            return Array(connections.values).flatMap { end($0) ?? [] }
        }
        for channel in channels {
            try? await channel.close().get()
        }
        eventQueue.finish()
    }

    // MARK: - Interface

    public func dispatch(_ command: InterfaceCommand) async {
        switch command {
        case .connect(let pid):
            openConnection(to: pid)
        case .send(let pid, let msg):
            sendMessage(to: pid, msg)
        case .disconnect(let pid):
            closeConnection(to: pid)
        }
    }

    // MARK: - Per-peer connection state

    /// One connection attempt and the connection that it leads to. The object
    /// identity separates it from earlier and later connections to the same
    /// peer. All fields are guarded by the interface's lock.
    fileprivate final class PeerConnection: @unchecked Sendable {
        enum Phase { case waiting, dialling, open, ended }

        let pid: PeerID
        var phase: Phase = .waiting
        /// Every channel made for this connection. A dial to a name with
        /// several addresses can create more than one.
        var channels: [Channel] = []
        /// The channel that won the dial.
        var channel: Channel?
        var pendingWriteBytes = 0
        /// Messages that the reader of `events` has not taken yet.
        var pendingMessages = 0
        var isReadingPaused = false

        init(pid: PeerID) { self.pid = pid }
    }

    /// End a connection and report it once. The caller holds the lock and
    /// closes the returned channels after releasing it. Returns `nil` if the
    /// connection had already ended.
    private func end(_ conn: PeerConnection, error: (any Error)? = nil) -> [Channel]? {
        guard conn.phase != .ended else { return nil }
        conn.phase = .ended
        if connections[conn.pid] === conn {
            connections.removeValue(forKey: conn.pid)
        }
        if let error {
            eventQueue.append(.errored(conn.pid, error))
        }
        eventQueue.append(.disconnected(conn.pid))
        defer { conn.channels.removeAll() }
        return conn.channels
    }

    fileprivate func finish(_ conn: PeerConnection, error: (any Error)? = nil) {
        guard let channels = lock.withLock({ end(conn, error: error) }) else { return }
        if let error {
            logger.error(
                "closing connection",
                metadata: ["peer": "\(conn.pid)", "error": "\(error)"]
            )
        }
        for channel in channels { channel.close(promise: nil) }
    }

    fileprivate func deliver(_ message: AnyMiniProtocolMessage, from conn: PeerConnection) {
        // Runs on the channel's event loop, so a pause takes effect before the
        // resume that `messageTaken` may request at the same time.
        let (isFlooding, channelToPause) = lock.withLock { () -> (Bool, Channel?) in
            guard conn.phase == .open else { return (false, nil) }
            guard conn.pendingMessages < limits.maxPendingMessages else { return (true, nil) }
            conn.pendingMessages += 1
            eventQueue.append(.messageReceived(conn.pid, message), from: conn)
            guard !conn.isReadingPaused, conn.pendingMessages > pauseMark else {
                return (false, nil)
            }
            conn.isReadingPaused = true
            return (false, conn.channel)
        }
        if isFlooding {
            finish(conn, error: NIOInterfaceError(description: "too many messages wait to be handled"))
        }
        channelToPause?.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
    }

    /// Pause above this number of waiting messages, resume at half of it.
    private var pauseMark: Int { max(1, limits.maxPendingMessages / 8) }

    private func messageTaken(from conn: PeerConnection) {
        let channelToResume = lock.withLock { () -> Channel? in
            conn.pendingMessages -= 1
            guard conn.phase == .open, conn.isReadingPaused,
                  conn.pendingMessages <= pauseMark / 2 else { return nil }
            conn.isReadingPaused = false
            return conn.channel
        }
        channelToResume?.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
    }

    // MARK: - Connect

    private func openConnection(to pid: PeerID) {
        lock.withLock {
            // Idempotent: a live connection or a dial in progress is kept.
            guard !isClosed, connections[pid] == nil else { return }
            let conn = PeerConnection(pid: pid)
            connections[pid] = conn
            waitingDials.append(conn)
        }
        startWaitingDials()
    }

    private func startWaitingDials() {
        let ready = lock.withLock { () -> [PeerConnection] in
            // Drop dials that were cancelled while they waited.
            waitingDials.removeAll { $0.phase != .waiting }
            let free = max(0, max(1, limits.maxConcurrentDials) - runningDials)
            let next = Array(waitingDials.prefix(free))
            waitingDials.removeFirst(next.count)
            for conn in next { conn.phase = .dialling }
            runningDials += next.count
            return next
        }
        for conn in ready { dial(conn) }
    }

    private func dial(_ conn: PeerConnection) {
        let maxSDU = maxSDUSize
        ClientBootstrap(group: group)
            .connectTimeout(TimeAmount(limits.connectTimeout))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            // Reading starts after `connected` is reported, so no message can
            // be reported before it.
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelInitializer { [weak self] channel in
                // A dial that was cancelled must not open a socket.
                guard let self, self.adopt(channel, for: conn) else {
                    return channel.eventLoop.makeFailedFuture(ChannelError.alreadyClosed)
                }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        MessageToByteHandler(MuxFrameEncoder()),
                        ByteToMessageHandler(
                            MuxFrameDecoder(
                                maxPayloadSize: maxSDU,
                                logger: LoggerFactory.logger(subsystem: "mux")
                            )
                        ),
                        PeerInboundHandler(interface: self, connection: conn),
                    ])
                }
            }
            .connect(host: conn.pid.host, port: Int(conn.pid.port))
            .whenComplete { [weak self] result in
                guard let self else {
                    if case .success(let channel) = result { channel.close(promise: nil) }
                    return
                }
                self.dialEnded(conn, result)
            }
    }

    /// Record a channel made for `conn` so that a disconnect can close it.
    /// Returns `false` if the connection has already ended.
    private func adopt(_ channel: Channel, for conn: PeerConnection) -> Bool {
        lock.withLock {
            guard conn.phase == .dialling else { return false }
            conn.channels.append(channel)
            return true
        }
    }

    private func dialEnded(_ conn: PeerConnection, _ result: Result<Channel, Error>) {
        lock.withLock { runningDials -= 1 }
        defer { startWaitingDials() }

        switch result {
        case .failure(let error):
            finish(conn, error: error)

        case .success(let channel):
            let isOpen = lock.withLock { () -> Bool in
                guard conn.phase == .dialling else { return false }
                conn.phase = .open
                conn.channel = channel
                conn.channels = [channel]
                eventQueue.append(.connected(conn.pid))
                return true
            }
            guard isOpen else {
                channel.close(promise: nil)
                return
            }
            channel.closeFuture.whenComplete { [weak self] _ in self?.finish(conn) }
            channel.setOption(ChannelOptions.autoRead, value: true)
                .whenFailure { [weak self] in self?.finish(conn, error: $0) }
        }
    }

    // MARK: - Send

    private func sendMessage(to pid: PeerID, _ message: AnyMiniProtocolMessage) {
        let open = lock.withLock { () -> (PeerConnection, Channel)? in
            guard let conn = connections[pid], conn.phase == .open,
                  let channel = conn.channel else { return nil }
            return (conn, channel)
        }
        guard let (conn, channel) = open else {
            logger.warning(
                "send to unknown/closed peer dropped",
                metadata: ["peer": "\(pid)", "protocol": "\(message.protocolName)"]
            )
            return
        }

        var payload: ByteBuffer
        do {
            payload = try encodeOutbound(message, allocator: channel.allocator)
        } catch {
            finish(conn, error: error)
            return
        }

        let size = payload.readableBytes
        let fits = lock.withLock { () -> Bool in
            guard conn.pendingWriteBytes + size <= limits.maxPendingWriteBytes else { return false }
            conn.pendingWriteBytes += size
            return true
        }
        guard fits else {
            finish(conn, error: NIOInterfaceError(description: "too many bytes wait to be written"))
            return
        }

        // Every write of this peer is queued on the channel's event loop, so
        // the order of the commands is kept without waiting here.
        let written = channel.eventLoop.makePromise(of: Void.self)
        let deadline = channel.eventLoop.scheduleTask(in: TimeAmount(limits.writeTimeout)) {
            [weak self] in
            self?.finish(conn, error: NIOInterfaceError(description: "write timed out"))
        }
        written.futureResult.whenComplete { [weak self] result in
            deadline.cancel()
            guard let self else { return }
            self.lock.withLock { conn.pendingWriteBytes -= size }
            if case .failure(let error) = result { self.finish(conn, error: error) }
        }

        let protocolID = wireProtocolID(of: message)
        let segmentSize = min(max(1, maxSDUSize), Int(UInt16.max))
        while payload.readableBytes > segmentSize,
              let segment = payload.readSlice(length: segmentSize) {
            channel.write(
                MuxSDU(timestamp: currentTimestamp(), protocolID: protocolID, payload: segment),
                promise: nil
            )
        }
        channel.writeAndFlush(
            MuxSDU(timestamp: currentTimestamp(), protocolID: protocolID, payload: payload),
            promise: written
        )
    }

    /// The protocol number with the direction bit. We are the initiator of
    /// every protocol; only a peer-sharing reply is sent as the responder.
    private func wireProtocolID(of message: AnyMiniProtocolMessage) -> UInt16 {
        if case .peerSharing(.sharePeers) = message {
            return message.protocolID | 0x8000
        }
        return message.protocolID
    }

    private func encodeOutbound(
        _ message: AnyMiniProtocolMessage,
        allocator: ByteBufferAllocator
    ) throws -> ByteBuffer {
        switch message {
        case .handshake(let m):
            return try HandshakeCodec(mode: .nodeToNode).encode(m, allocator: allocator)
        case .keepAlive(let m):
            return try KeepAliveCodec().encode(m, allocator: allocator)
        case .peerSharing(let m):
            return try PeerSharingCodec().encode(m, allocator: allocator)
        case .chainSync(let m):
            return try ChainSyncCodec().encode(m, allocator: allocator)
        case .blockFetch(let m):
            return try BlockFetchCodec().encode(m, allocator: allocator)
        case .txSubmission2(let m):
            return try TxSubmission2Codec().encode(m, allocator: allocator)
        }
    }

    // MARK: - Disconnect

    /// Ends the connection at once: writes that still wait are dropped and a
    /// dial in progress is cancelled.
    private func closeConnection(to pid: PeerID) {
        guard let conn = lock.withLock({ connections[pid] }) else { return }
        finish(conn)
    }

    // MARK: - Helpers

    private func currentTimestamp() -> UInt32 {
        UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1000)
    }
}

// MARK: - Event queue

/// The events that wait for the reader of `NIOInterface.events`. Tells the
/// interface when a peer's message is taken.
private final class EventQueue: @unchecked Sendable {
    private typealias Entry = (event: InterfaceEvent, sender: NIOInterface.PeerConnection?)

    private let lock = NSLock()
    private var entries: CircularBuffer<Entry> = []
    private var readers: CircularBuffer<CheckedContinuation<Entry?, Never>> = []
    private var isFinished = false

    /// Set once, before the queue is used.
    var onMessageTaken: (@Sendable (NIOInterface.PeerConnection) -> Void)?

    /// `sender` is given for messages only.
    func append(_ event: InterfaceEvent, from sender: NIOInterface.PeerConnection? = nil) {
        let entry: Entry = (event, sender)
        let reader = lock.withLock { () -> CheckedContinuation<Entry?, Never>? in
            guard !isFinished else { return nil }
            if let reader = readers.popFirst() { return reader }
            entries.append(entry)
            return nil
        }
        reader?.resume(returning: entry)
    }

    /// The next event, or `nil` after the last one.
    func next() async -> InterfaceEvent? {
        let entry = await withCheckedContinuation { (reader: CheckedContinuation<Entry?, Never>) in
            let ready = lock.withLock { () -> Entry?? in
                if let first = entries.popFirst() { return .some(first) }
                if isFinished { return .some(nil) }
                readers.append(reader)
                return nil
            }
            if let ready { reader.resume(returning: ready) }
        }
        if let sender = entry?.sender { onMessageTaken?(sender) }
        return entry?.event
    }

    func finish(discarding: Bool = false) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Entry?, Never>] in
            isFinished = true
            if discarding { entries.removeAll() }
            defer { readers.removeAll() }
            return Array(readers)
        }
        for reader in waiting { reader.resume(returning: nil) }
    }
}

// MARK: - Inbound

/// Last handler of a peer's channel. Joins the segments of each message,
/// decodes it and reports it to the interface, in the order of arrival.
///
/// The direction bit is part of the dispatch: a segment that the peer sends as
/// the initiator is never taken as the reply to one of our own requests.
private final class PeerInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = MuxSDU

    /// Bytes of an unfinished message. Only used on the channel's event loop.
    private struct Partial {
        var buffer = ByteBuffer()
        var segments = 0
    }

    /// Bounds the work of a message that never ends: it is decoded again for
    /// each segment that arrives.
    private static let maxSegmentsPerMessage = 256

    private weak var interface: NIOInterface?
    private let connection: NIOInterface.PeerConnection
    private var partials: [UInt16: Partial] = [:]
    private var failed = false

    init(interface: NIOInterface, connection: NIOInterface.PeerConnection) {
        self.interface = interface
        self.connection = connection
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !failed else { return }
        let sdu = unwrapInboundIn(data)
        do {
            try receive(sdu)
        } catch let error as UnsupportedPeerProtocolError {
            fail(error)
        } catch {
            fail(PeerViolationError(error))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // Framing errors come from the peer's bytes, other errors from the
        // socket. A segment that is cut short means the connection was lost.
        switch error {
        case MuxError.incompleteFrame: fail(error)
        case is MuxError:              fail(PeerViolationError(error))
        default:                       fail(error)
        }
    }

    private func fail(_ error: any Error) {
        failed = true
        partials.removeAll()
        interface?.finish(connection, error: error)
    }

    private func receive(_ sdu: MuxSDU) throws {
        let id = sdu.miniProtocolID
        // The peer can only start peer sharing here. It has no other responder.
        guard sdu.isResponder || id == MuxSDU.ProtocolID.peerSharing else {
            throw UnsupportedPeerProtocolError(protocolID: id)
        }

        switch id {
        case MuxSDU.ProtocolID.handshake:
            try decode(sdu, with: HandshakeCodec(mode: .nodeToNode)) { .handshake($0) }
        case MuxSDU.ProtocolID.keepAlive:
            try decode(sdu, with: KeepAliveCodec()) { .keepAlive($0) }
        case MuxSDU.ProtocolID.peerSharing:
            let fromInitiator = !sdu.isResponder
            try decode(sdu, with: PeerSharingCodec()) { message in
                let isReply = if case .sharePeers = message { true } else { false }
                guard isReply != fromInitiator else {
                    throw NIOInterfaceError(description: "peer-sharing message in the wrong direction")
                }
                return .peerSharing(message)
            }
        case MuxSDU.ProtocolID.chainSync:
            try decode(sdu, with: ChainSyncCodec(), limit: 1_048_576) { .chainSync($0) }
        case MuxSDU.ProtocolID.blockFetch:
            try decode(sdu, with: BlockFetchCodec(), limit: 1_048_576) { .blockFetch($0) }
        case MuxSDU.ProtocolID.txSubmission2:
            try decode(sdu, with: TxSubmission2Codec(), limit: 1_048_576) { .txSubmission2($0) }
        default:
            break  // unknown protocol: nothing waits for it
        }
    }

    private func decode<C: ProtocolCodec>(
        _ sdu: MuxSDU,
        with codec: C,
        limit: Int = 65_535,
        wrap: (C.Message) throws -> AnyMiniProtocolMessage
    ) throws {
        // Keyed by the raw field, so the two directions do not mix.
        var partial = partials.removeValue(forKey: sdu.protocolID) ?? Partial()
        partial.buffer.writeImmutableBuffer(sdu.payload)
        partial.segments += 1

        while partial.buffer.readableBytes > 0 {
            var probe = partial.buffer
            let message: C.Message
            do {
                message = try codec.decode(&probe)
            } catch CBORError.truncated {
                guard partial.buffer.readableBytes <= limit,
                      partial.segments < Self.maxSegmentsPerMessage else {
                    throw NIOInterfaceError(description: "message is too long")
                }
                partial.buffer.discardReadBytes()
                partials[sdu.protocolID] = partial
                return
            }
            // A codec that consumes nothing would loop here for ever.
            guard probe.readerIndex > partial.buffer.readerIndex else {
                throw NIOInterfaceError(description: "empty message")
            }
            partial.buffer = probe
            partial.segments = 1
            interface?.deliver(try wrap(message), from: connection)
        }
    }
}

/// A failure found by `NIOInterface` itself. Carries only a description.
public struct NIOInterfaceError: Error, Sendable, CustomStringConvertible {
    public let description: String
    public init(description: String) { self.description = description }
}
