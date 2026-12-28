import Foundation
import NIOCore
import NIOPosix

@testable import SwiftCardanoNetwork

// MARK: - Hex

/// The bytes of a hexadecimal string. Spaces are ignored.
func hexBytes(_ hex: String) -> [UInt8] {
    let digits = hex.utf8.filter { $0 != 0x20 }.map { digit -> UInt8 in
        switch digit {
        case 0x30...0x39: return digit - 0x30
        case 0x61...0x66: return digit - 0x61 + 10
        case 0x41...0x46: return digit - 0x41 + 10
        default: preconditionFailure("not a hexadecimal digit")
        }
    }
    precondition(digits.count.isMultiple(of: 2))
    return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
}

extension ByteBuffer {
    init(hex: String) { self.init(bytes: hexBytes(hex)) }
}

// MARK: - ScriptedNode

/// A server that answers with fixed bytes.
///
/// `MockCardanoNode` writes its answers with this library's own codecs, so it cannot
/// show how the library reads what a real node or a hostile peer writes. This server
/// frames the mux segments itself and sends exactly the bytes a test gives it.
final class ScriptedNode: Sendable {

    /// Gives the payloads to send in answer to one received payload.
    typealias Script = @Sendable (_ protocolID: UInt16, _ payload: [UInt8]) -> [[UInt8]]

    /// Accepts node-to-node version 14 on mainnet.
    static let acceptNodeToNode = hexBytes("83 01 0e 84 1a 2d964a09 f4 00 f4")

    /// Accepts node-to-client `version` (with bit 15) on mainnet.
    static func acceptNodeToClient(_ version: UInt16) -> [UInt8] {
        [0x83, 0x01, 0x19, UInt8(version >> 8), UInt8(version & 0xFF)]
            + hexBytes("82 1a 2d964a09 f4")
    }

    /// The payloads received, in order, without the handshake.
    var received: [(protocolID: UInt16, payload: [UInt8])] {
        log.entries.filter { $0.protocolID != MuxSDU.ProtocolID.handshake }
    }

    private let log: ScriptedNodeLog
    private let server: Channel
    private let socketPath: String?

    /// Listens on a loopback TCP port.
    /// - Parameter handshake: The answer to the version proposal.
    convenience init(
        handshake: [UInt8] = acceptNodeToNode, script: @escaping Script
    ) async throws {
        try await self.init(handshakeSegments: [handshake], script: script)
    }

    /// Listens on a loopback TCP port, and answers the version proposal in several segments.
    init(handshakeSegments: [[UInt8]], script: @escaping Script) async throws {
        let log = ScriptedNodeLog()
        self.log = log
        self.socketPath = nil
        self.server = try await Self.bootstrap(handshakeSegments, log, script)
            .bind(host: "127.0.0.1", port: 0).get()
    }

    /// Listens on a Unix socket and accepts node-to-client `version`.
    init(ntcVersion version: UInt16, script: @escaping Script) async throws {
        let log = ScriptedNodeLog()
        self.log = log
        let path = "/tmp/scn-\(UUID().uuidString.prefix(8)).sock"
        self.socketPath = path
        self.server = try await Self.bootstrap([Self.acceptNodeToClient(version)], log, script)
            .bind(unixDomainSocketPath: path, cleanupExistingSocketFile: true).get()
    }

    private static func bootstrap(
        _ handshake: [[UInt8]], _ log: ScriptedNodeLog,
        _ script: @escaping Script
    ) -> ServerBootstrap {
        ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        ScriptHandler(handshake: handshake, log: log, script: script))
                }
            }
    }

    /// The configuration that connects to this node.
    var configuration: CardanoNetworkConfiguration {
        var config = CardanoNetworkConfiguration()
        config.connection.host = "127.0.0.1"
        config.connection.port = server.localAddress?.port ?? 0
        config.connection.socketPath = socketPath
        // A script answers every message the same way, a KeepAlive probe as well.
        config.protocol.keepAliveIntervalSeconds = 0
        return config
    }

    func stop() async {
        try? await server.close()
        if let socketPath { try? FileManager.default.removeItem(atPath: socketPath) }
    }

    /// Run `body` with a node-to-client connection to a node that uses `script`.
    static func withClient<Result: Sendable>(
        version: UInt16 = NodeToClientVersion.v22, script: @escaping Script,
        _ body: @Sendable (NodeToClientConnection, ScriptedNode) async throws -> Result
    ) async throws -> Result {
        let node = try await ScriptedNode(ntcVersion: version, script: script)
        do {
            let result = try await CardanoNode.withClient(config: node.configuration) {
                try await body($0, node)
            }
            await node.stop()
            return result
        } catch {
            await node.stop()
            throw error
        }
    }

    /// Run `body` with a node-to-node connection to a peer that uses `script`.
    static func withPeer<Result: Sendable>(
        handshake: [UInt8] = acceptNodeToNode, script: @escaping Script,
        _ body: @Sendable (NodeToNodeConnection, ScriptedNode) async throws -> Result
    ) async throws -> Result {
        try await withPeer(handshakeSegments: [handshake], script: script, body)
    }

    /// The same, with the answer to the version proposal cut into segments.
    static func withPeer<Result: Sendable>(
        handshakeSegments: [[UInt8]], script: @escaping Script,
        _ body: @Sendable (NodeToNodeConnection, ScriptedNode) async throws -> Result
    ) async throws -> Result {
        let node = try await ScriptedNode(handshakeSegments: handshakeSegments, script: script)
        do {
            let result = try await CardanoNode.withNode(config: node.configuration) {
                try await body($0, node)
            }
            await node.stop()
            return result
        } catch {
            await node.stop()
            throw error
        }
    }

    /// A script that answers every ledger state query with `result`, the CBOR of the
    /// value inside the query envelope.
    static func ledgerState(_ result: [UInt8]) -> Script {
        { protocolID, payload in
            guard protocolID == MuxSDU.ProtocolID.localStateQuery, payload.count > 1 else {
                return []
            }
            switch payload[1] {
            case 0, 6, 8: return [[0x81, 0x01]]  // acquired
            case 3: return [[0x82, 0x04, 0x81] + result]
            default: return []
            }
        }
    }
}

private final class ScriptedNodeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(protocolID: UInt16, payload: [UInt8])] = []

    var entries: [(protocolID: UInt16, payload: [UInt8])] { lock.withLock { stored } }

    func append(_ protocolID: UInt16, _ payload: [UInt8]) {
        lock.withLock { stored.append((protocolID, payload)) }
    }
}

private final class ScriptHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let handshake: [[UInt8]]
    private let log: ScriptedNodeLog
    private let script: ScriptedNode.Script
    private var pending = ByteBuffer()

    init(
        handshake: [[UInt8]], log: ScriptedNodeLog,
        script: @escaping ScriptedNode.Script
    ) {
        self.handshake = handshake
        self.log = log
        self.script = script
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var data = unwrapInboundIn(data)
        pending.writeBuffer(&data)
        while let length = pending.getInteger(at: pending.readerIndex + 6, as: UInt16.self),
            pending.readableBytes >= 8 + Int(length)
        {
            pending.moveReaderIndex(forwardBy: 4)
            let protocolID = (pending.readInteger(as: UInt16.self) ?? 0) & 0x7FFF
            pending.moveReaderIndex(forwardBy: 2)
            let payload = pending.readBytes(length: Int(length)) ?? []
            log.append(protocolID, payload)

            let isHandshake = protocolID == MuxSDU.ProtocolID.handshake
            for answer in isHandshake ? handshake : script(protocolID, payload) {
                send(answer, protocolID: protocolID, context: context)
            }
        }
        context.flush()
    }

    /// Write `payload` in segments of at most 12,288 bytes with the responder bit set.
    private func send(_ payload: [UInt8], protocolID: UInt16, context: ChannelHandlerContext) {
        var rest = payload[...]
        while !rest.isEmpty {
            let segment = rest.prefix(12_288)
            rest = rest.dropFirst(12_288)
            var frame = context.channel.allocator.buffer(capacity: 8 + segment.count)
            frame.writeInteger(UInt32(0))
            frame.writeInteger(protocolID | 0x8000)
            frame.writeInteger(UInt16(segment.count))
            frame.writeBytes(segment)
            context.write(wrapOutboundOut(frame), promise: nil)
        }
    }
}
