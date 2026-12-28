import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import SwiftCardanoNetwork

/// A server that a test drives by hand.
///
/// It accepts the handshake, records what it receives, and sends only what the test
/// tells it to, when the test tells it to.
final class ManualPeer: Sendable {

    struct Message: Sendable, Equatable {
        let protocolID: UInt16
        let payload: [UInt8]
    }

    fileprivate struct State {
        var received: [Message] = []
        var channel: Channel?
        var isDisconnected = false
        var automatic: @Sendable (Message) -> [[UInt8]] = { _ in [] }
    }

    fileprivate let state = Locked(State())
    private let server: Channel
    private let socketPath: String?

    /// - Parameters:
    ///   - handshake: The answer to the version proposal, or `nil` to stay silent.
    ///   - local: Listen on a Unix socket instead of a loopback TCP port.
    ///   - reads: Whether the peer reads after the handshake.
    init(
        handshake: [UInt8]? = ScriptedNode.acceptNodeToNode, local: Bool = false, reads: Bool = true
    ) async throws {
        let state = self.state
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                state.withLock { $0.channel = channel }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        ManualPeerHandler(handshake: handshake, reads: reads, state: state))
                }
            }
        if local {
            let path = "/tmp/scn-\(UUID().uuidString.prefix(8)).sock"
            socketPath = path
            server = try await bootstrap
                .bind(unixDomainSocketPath: path, cleanupExistingSocketFile: true).get()
        } else {
            socketPath = nil
            server = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        }
    }

    var configuration: CardanoNetworkConfiguration {
        var config = CardanoNetworkConfiguration()
        config.connection.host = "127.0.0.1"
        config.connection.port = server.localAddress?.port ?? 0
        config.connection.socketPath = socketPath
        config.protocol.keepAliveIntervalSeconds = 0
        return config
    }

    /// What was received after the handshake, for one protocol.
    func received(_ protocolID: UInt16) -> [[UInt8]] {
        state.withLock { $0.received }.filter { $0.protocolID == protocolID }.map(\.payload)
    }

    var isDisconnected: Bool { state.withLock { $0.isDisconnected } }

    /// Answer every message at once.
    func answer(_ script: @escaping @Sendable (Message) -> [[UInt8]]) {
        state.withLock { $0.automatic = script }
    }

    /// Send a payload as the responder, in segments of `segmentSize`.
    func send(_ payload: [UInt8], _ protocolID: UInt16, segmentSize: Int = 12_288) async throws {
        try await write(ManualPeer.frames(payload, protocolID | 0x8000, segmentSize: segmentSize))
    }

    /// Write bytes that are not framed.
    func write(_ bytes: [UInt8]) async throws {
        guard let channel = state.withLock({ $0.channel }) else { return }
        try await channel.writeAndFlush(ByteBuffer(bytes: bytes)).get()
    }

    static func frames(_ payload: [UInt8], _ field: UInt16, segmentSize: Int = 12_288) -> [UInt8] {
        var out: [UInt8] = []
        var rest = payload[...]
        repeat {
            let segment = rest.prefix(segmentSize)
            rest = rest.dropFirst(segmentSize)
            let length = UInt16(segment.count)
            out += [0, 0, 0, 0, UInt8(field >> 8), UInt8(field & 0xFF)]
            out += [UInt8(length >> 8), UInt8(length & 0xFF)]
            out += segment
        } while !rest.isEmpty
        return out
    }

    /// Wait until at least `count` messages of a protocol have come in.
    @discardableResult
    func waitFor(_ count: Int, _ protocolID: UInt16) async throws -> [[UInt8]] {
        try await eventually { self.received(protocolID).count >= count }
        return received(protocolID)
    }

    func waitForDisconnect() async throws {
        try await eventually { self.isDisconnected }
    }

    func stop() async {
        try? await state.withLock { $0.channel }?.close()
        try? await server.close()
        if let socketPath { try? FileManager.default.removeItem(atPath: socketPath) }
    }

    /// Run `body` with a node-to-node connection to a new peer.
    static func withPeer(
        reads: Bool = true,
        _ change: (inout CardanoNetworkConfiguration) -> Void = { _ in },
        _ body: (NodeToNodeConnection, ManualPeer) async throws -> Void
    ) async throws {
        let peer = try await ManualPeer(reads: reads)
        var config = peer.configuration
        change(&config)
        let connection = try await CardanoNode.connectToNode(config: config)
        do {
            try await body(connection, peer)
        } catch {
            await connection.close()
            await peer.stop()
            throw error
        }
        await connection.close()
        await peer.stop()
    }

    /// Run `body` with a node-to-client connection to a new peer.
    static func withLocalNode(
        _ body: (NodeToClientConnection, ManualPeer) async throws -> Void
    ) async throws {
        let peer = try await ManualPeer(
            handshake: ScriptedNode.acceptNodeToClient(NodeToClientVersion.v22), local: true)
        let connection = try await CardanoNode.connectToClient(config: peer.configuration)
        do {
            try await body(connection, peer)
        } catch {
            await connection.close()
            await peer.stop()
            throw error
        }
        await connection.close()
        await peer.stop()
    }
}

struct WaitedTooLong: Error {}

/// Wait until `condition` holds, for at most `seconds`.
func eventually(within seconds: Double = 5, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw WaitedTooLong() }
        try await Task.sleep(for: .milliseconds(2))
    }
}

/// The error that `work` throws, or `nil`. Fails when it takes longer than `seconds`.
func failure<Output: Sendable>(
    within seconds: Double = 5, _ work: @escaping @Sendable () async throws -> Output
) async throws -> (any Error)? {
    let result = OneShot<(any Error)?>()
    let task = Task {
        do {
            _ = try await work()
            result.settle(.success(nil))
        } catch {
            result.settle(.success(error))
        }
    }
    let limit = Task {
        try await Task.sleep(for: .seconds(seconds))
        result.settle(.failure(WaitedTooLong()))
    }
    defer {
        limit.cancel()
        task.cancel()
    }
    return try await result.value()
}

private final class ManualPeerHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let handshake: [UInt8]?
    private let reads: Bool
    private let state: Locked<ManualPeer.State>
    private var pending = ByteBuffer()

    init(handshake: [UInt8]?, reads: Bool, state: Locked<ManualPeer.State>) {
        self.handshake = handshake
        self.reads = reads
        self.state = state
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var data = unwrapInboundIn(data)
        pending.writeBuffer(&data)
        while let length = pending.getInteger(at: pending.readerIndex + 6, as: UInt16.self),
            pending.readableBytes >= 8 + Int(length)
        {
            pending.moveReaderIndex(forwardBy: 4)
            let field = pending.readInteger(as: UInt16.self) ?? 0
            pending.moveReaderIndex(forwardBy: 2)
            let message = ManualPeer.Message(
                protocolID: field, payload: pending.readBytes(length: Int(length)) ?? [])

            if message.protocolID == MuxSDU.ProtocolID.handshake {
                if let handshake { answer([handshake], message, context) }
                if !reads { context.channel.setOption(.autoRead, value: false).whenFailure { _ in } }
            } else {
                let script = state.withLock { state in
                    state.received.append(message)
                    return state.automatic
                }
                answer(script(message), message, context)
            }
        }
    }

    private func answer(
        _ payloads: [[UInt8]], _ message: ManualPeer.Message, _ context: ChannelHandlerContext
    ) {
        for payload in payloads {
            let frames = ManualPeer.frames(payload, message.protocolID | 0x8000)
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: frames)), promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        state.withLock { $0.isDisconnected = true }
    }
}
