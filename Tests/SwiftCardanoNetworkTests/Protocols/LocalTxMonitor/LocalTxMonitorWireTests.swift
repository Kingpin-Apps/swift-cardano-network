import Foundation
import Logging
import NIOCore
import NIOEmbedded
import Testing

@testable import SwiftCardanoNetwork

/// Follows the node's rules for a mempool snapshot: an acquire while a snapshot is held
/// gets no answer until the mempool changes, which never happens here.
private final class MempoolNode: @unchecked Sendable {
    private let lock = NSLock()
    private var isAcquired = false
    private var transactions: [String]
    private let sizes: String
    private let presence: String
    private let measures: String

    init(
        transactions: [String] = [], sizes: String = "82 0a 83 03 02 01",
        presence: String = "82 08 f4", measures: String = "83 0c 01 a0"
    ) {
        self.transactions = transactions
        self.sizes = sizes
        self.presence = presence
        self.measures = measures
    }

    func answer(_ protocolID: UInt16, _ payload: [UInt8]) -> [[UInt8]] {
        guard protocolID == MuxSDU.ProtocolID.localTxMonitor, payload.count > 1 else { return [] }
        return lock.withLock {
            switch payload[1] {
            case 1:
                guard !isAcquired else { return [] }
                isAcquired = true
                return [hexBytes("82 02 05")]
            case 3:
                isAcquired = false
                return []
            case 5: return [hexBytes(transactions.isEmpty ? "81 06" : transactions.removeFirst())]
            case 7: return [hexBytes(presence)]
            case 9: return [hexBytes(sizes)]
            case 11: return [hexBytes(measures)]
            default: return []
            }
        }
    }
}

@Suite("LocalTxMonitor with the bytes of a node")
struct LocalTxMonitorWireTests {

    /// `[6, [6, 24([{}, {}, true, null])]]`
    private static let conwayTransaction = "82 06 82 06 d818 45 84a0a0f5f6"

    /// Cancels `body` instead of waiting for a reply that never comes.
    private static func soon<Result: Sendable>(
        _ body: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let call = Task { try await body() }
        let timer = Task {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            call.cancel()
        }
        defer { timer.cancel() }
        return try await call.value
    }

    @Test("A snapshot returns the transactions with their era, and later calls work")
    func snapshot() async throws {
        let mempool = MempoolNode(transactions: [
            Self.conwayTransaction, "82 06 45 84a0a0f5f6",
        ])
        try await ScriptedNode.withClient(script: mempool.answer) { client, _ in
            let (slotNo, transactions) = try await client.txMonitor.snapshot()
            #expect(slotNo == 5)
            #expect(transactions.map(\.era) == [CardanoEraIndex.conway, nil])
            for transaction in transactions {
                #expect(Array(transaction.rawCBOR.readableBytesView) == hexBytes("84a0a0f5f6"))
            }
            let sizes = try await Self.soon { try await client.mempoolSizes() }
            #expect(sizes.numberOfTxs == 1)
        }
    }

    @Test("The codec writes the forms that it reads, and refuses others")
    func codec() throws {
        let codec = LocalTxMonitorCodec()
        for hex in [Self.conwayTransaction, "82 06 45 84a0a0f5f6", "81 06"] {
            var buffer = ByteBuffer(hex: hex)
            let written = try codec.encode(codec.decode(&buffer), allocator: .init())
            #expect(Array(written.readableBytesView) == hexBytes(hex))
        }
        for hex in ["82 06 83 06 d818 41 00 00", "82 06 82 06 c1 41 00", "82 06 82 06 41 00"] {
            var buffer = ByteBuffer(hex: hex)
            #expect(throws: (any Error).self) { try codec.decode(&buffer) }
        }
    }

    private typealias Call = @Sendable (NodeToClientConnection) async throws -> Void

    private static let calls: [Call] = [
        { _ = try await $0.txMonitor.snapshot() },
        { _ = try await $0.txMonitor.sizes() },
        { _ = try await $0.txMonitor.measures() },
        { _ = try await $0.txMonitor.hasTx([UInt8](repeating: 1, count: 32)) },
    ]

    @Test("After a reply that cannot be read, no later call waits for the node", arguments: 0..<4)
    func unreadableReply(index: Int) async throws {
        let mempool = MempoolNode(
            transactions: ["82 06 01"], sizes: "82 0a 01", presence: "82 08 01",
            measures: "82 0c 01")
        let call = Self.calls[index]
        try await ScriptedNode.withClient(
            version: NodeToClientVersion.v23, script: mempool.answer
        ) { client, node in
            await #expect(throws: (any Error).self) { try await call(client) }
            // The snapshot is still held, so the connection has to be closed.
            #expect(node.received.allSatisfy { $0.payload != [0x81, 0x03] })
            do {
                _ = try await Self.soon { try await client.mempoolSizes() }
                Issue.record("The call was answered")
            } catch is CancellationError {
                Issue.record("The call waited for the mempool to change")
            } catch {}
        }
    }

    @Test("Every call releases its snapshot", arguments: 0..<4)
    func release(index: Int) async throws {
        let call = Self.calls[index]
        try await ScriptedNode.withClient(
            version: NodeToClientVersion.v23, script: MempoolNode().answer
        ) { client, _ in
            for _ in 0..<2 { try await Self.soon { try await call(client) } }
        }
    }

    @Test("An acquire that was not sent leaves the shared connection open")
    func acquireNotSent() async throws {
        let logger = Logger(label: "test")
        let (channel, demux) = try await makeChannel(logger)
        try await channel.pipeline.addHandler(FirstWriteFails())
        let client = LocalTxMonitorClient(channel: channel, demux: demux, logger: logger)
        await #expect(throws: FirstWriteFails.Refused.self) { try await client.sizes() }
        #expect(channel.isActive)

        // The protocol is still idle, so the next call can ask again.
        let call = Task { try await client.sizes() }
        let sent = try await channel.waitForOutboundWrite(as: MuxSDU.self)
        #expect(Array(sent.payload.readableBytesView) == [0x81, 0x01])
        try await channel.close()
        await #expect(throws: (any Error).self) { try await call.value }
    }
}

/// Refuses the first write and passes on the others.
private final class FirstWriteFails: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = MuxSDU
    struct Refused: Error {}
    private var hasFailed = false

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if hasFailed {
            context.write(data, promise: promise)
        } else {
            hasFailed = true
            promise?.fail(Refused())
        }
    }
}
