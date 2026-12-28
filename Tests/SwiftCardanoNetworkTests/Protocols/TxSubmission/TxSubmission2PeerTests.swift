import Foundation
import NIOCore
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoNetwork

private let txProtocol = MuxSDU.ProtocolID.txSubmission2

/// Offers a fixed list of transactions, each once, and counts the calls.
private actor Mempool: TxSubmissionProvider {
    private var waiting: [TxIdWithSize]
    private let bodies: [TxId: ByteBuffer]
    private(set) var calls = 0
    private(set) var acknowledged = 0
    private let surplus: Int

    init(_ txs: [(byte: UInt8, size: Int)], surplus: Int = 0) {
        waiting = txs.map {
            TxIdWithSize(id: Array(repeating: $0.byte, count: 32), era: 6, size: UInt32($0.size))
        }
        bodies = Dictionary(uniqueKeysWithValues: txs.map {
            (Array(repeating: $0.byte, count: 32), ByteBuffer(repeating: $0.byte, count: $0.size))
        })
        self.surplus = surplus
    }

    func requestTxIds(blocking: Bool, ackCount: UInt16, reqCount: UInt16) -> [TxIdWithSize] {
        calls += 1
        acknowledged += Int(ackCount)
        let next = Array(waiting.prefix(Int(reqCount) + surplus))
        waiting.removeFirst(next.count)
        return next
    }

    func requestTxs(_ ids: [TxId]) -> [ByteBuffer] {
        calls += 1
        return ids.compactMap { bodies[$0] }
    }
}

@Suite("TxSubmission2 with a peer") struct TxSubmission2PeerTests {

    /// `[6, id]`
    private static func id(_ byte: UInt8) -> [UInt8] {
        [0x82, 0x06, 0x58, 0x20] + Array(repeating: byte, count: 32)
    }

    private static func request(_ ids: [UInt8]...) -> [UInt8] {
        [0x82, 0x02, 0x9f] + ids.joined() + [0xff]
    }

    @Test("the peer is told to start, and reads ids and transactions in the reference form")
    func conformingExchange() async throws {
        try await ManualPeer.withPeer { connection, peer in
            let mempool = Mempool([(0xaa, 5), (0xbb, 3)])
            let serve = Task { try await connection.serveTransactions(provider: mempool) }
            // The peer sends nothing until it has read the first message.
            #expect(try await peer.waitFor(1, txProtocol) == [[0x81, 0x06]])

            try await peer.send(hexBytes("84 00 f5 00 02"), txProtocol)
            #expect(try await peer.waitFor(2, txProtocol)[1] ==
                [0x82, 0x01, 0x9f, 0x82] + Self.id(0xaa) + [0x05, 0x82] + Self.id(0xbb) + [0x03, 0xff])

            try await peer.send(Self.request(Self.id(0xbb), Self.id(0xaa)), txProtocol)
            #expect(try await peer.waitFor(3, txProtocol)[2] ==
                hexBytes("82 03 9f 82 06 d8 18 43 bbbbbb 82 06 d8 18 45 aaaaaaaaaa ff"))

            // One stays outstanding, so this must not block.
            try await peer.send(hexBytes("84 00 f4 01 01"), txProtocol)
            #expect(try await peer.waitFor(4, txProtocol)[3] == [0x82, 0x01, 0x9f, 0xff])

            // Nothing is left: the app ends the protocol in the blocking state.
            try await peer.send(hexBytes("84 00 f5 01 01"), txProtocol)
            #expect(try await peer.waitFor(5, txProtocol)[4] == [0x81, 0x04])
            try await serve.value
            #expect(await mempool.acknowledged == 2)
            #expect(!peer.isDisconnected)

            await #expect(throws: TxSubmission2Error.alreadyStarted) {
                try await connection.serveTransactions(provider: mempool)
            }
        }
    }

    @Test("an impossible request ends the protocol before the provider is asked", arguments: [
        // After one advertised id: too many acknowledged, nothing requested in both
        // modes, a blocking request while the id is outstanding, a non-blocking one
        // while none is.
        (hexBytes("84 00 f4 19 ffff 00"), TxSubmission2Error.acknowledgedTooMany(acknowledged: 65_535, outstanding: 1)),
        (hexBytes("84 00 f5 02 01"), .acknowledgedTooMany(acknowledged: 2, outstanding: 1)),
        (hexBytes("84 00 f5 01 00"), .requestedNothing),
        (hexBytes("84 00 f4 00 00"), .requestedNothing),
        (hexBytes("84 00 f5 00 01"), .wrongRequestMode(blocking: true)),
        (hexBytes("84 00 f4 01 01"), .wrongRequestMode(blocking: false)),
        // An id that was not advertised, one of another era, and one twice.
        (request(id(0xbb)), .requestedUnknownTx(Array(repeating: 0xbb, count: 32))),
        (request([0x82, 0x05] + id(0xaa)[2...]), .requestedUnknownTx(Array(repeating: 0xaa, count: 32))),
        (request(id(0xaa), id(0xaa)), .requestedUnknownTx(Array(repeating: 0xaa, count: 32))),
    ] as [([UInt8], TxSubmission2Error)])
    func impossibleRequest(message: [UInt8], expected: TxSubmission2Error) async throws {
        try await ManualPeer.withPeer { connection, peer in
            let mempool = Mempool([(0xaa, 5), (0xbb, 3)])
            let serve = Task {
                try await failure { try await connection.serveTransactions(provider: mempool) }
            }
            try await peer.waitFor(1, txProtocol)
            try await peer.send(hexBytes("84 00 f5 00 01"), txProtocol)
            try await peer.waitFor(2, txProtocol)
            try await peer.send(message, txProtocol)
            #expect(try await serve.value as? TxSubmission2Error == expected)
            #expect(await mempool.calls == 1)
            try await peer.waitForDisconnect()
        }
    }

    @Test("a transaction can be asked for once until it is acknowledged")
    func repeatedRequest() async throws {
        try await ManualPeer.withPeer { connection, peer in
            let mempool = Mempool([(0xaa, 5), (0xbb, 3)])
            let serve = Task {
                try await failure { try await connection.serveTransactions(provider: mempool) }
            }
            try await peer.waitFor(1, txProtocol)
            try await peer.send(hexBytes("84 00 f5 00 02"), txProtocol)
            try await peer.waitFor(2, txProtocol)
            try await peer.send(Self.request(Self.id(0xaa)), txProtocol)
            try await peer.waitFor(3, txProtocol)
            try await peer.send(Self.request(Self.id(0xbb), Self.id(0xaa)), txProtocol)
            #expect(try await serve.value as? TxSubmission2Error
                == .requestedUnknownTx(Array(repeating: 0xaa, count: 32)))
            #expect(await mempool.calls == 2)
            try await peer.waitForDisconnect()
        }
    }

    @Test("requests are forgotten when their ids are acknowledged")
    func window() throws {
        let (a, b) = (EraTxId(era: 6, id: [1]), EraTxId(era: 6, id: [2]))
        var window = OutstandingTxIds()
        // `a` was advertised twice, and each entry can be asked for once.
        window.append([a, b, a])
        #expect(throws: TxSubmission2Error.requestedUnknownTx([1])) {
            var copy = window
            try copy.request([a, a])
        }
        try window.request([a])
        try window.acknowledge(1, requesting: 1, blocking: false)
        try window.request([a, b])
        #expect(throws: TxSubmission2Error.requestedUnknownTx([1])) { try window.request([a]) }
        try window.acknowledge(2, requesting: 1, blocking: true)
        window.append([a])
        try window.request([a])
    }

    @Test("transactions keep their eras when the provider leaves some out")
    func erasOfShortAnswer() throws {
        func tx(_ fee: UInt8) throws -> (id: TxId, body: ByteBuffer) {
            let input = [0x82, 0x58, 0x20] + [UInt8](repeating: fee, count: 32) + [0x00]
            let bytes = [0x84, 0xa3, 0x00, 0x81] + input + [0x01, 0x80, 0x02, fee, 0xa0, 0xf5, 0xf6]
            let id = try #require(try Transaction.fromCBOR(data: Data(bytes)).id)
            return (Array(id.payload), ByteBuffer(bytes: bytes))
        }
        let (first, second, third) = (try tx(1), try tx(2), try tx(3))
        let ids = [
            EraTxId(era: 5, id: first.id), EraTxId(era: 6, id: second.id), EraTxId(era: 5, id: third.id),
        ]
        func eras(_ bodies: [ByteBuffer], _ ids: [EraTxId]) throws -> [UInt64] {
            try TxSubmission2Client.withEras(bodies, requested: ids).map(\.era)
        }
        #expect(try eras([first.body, second.body, third.body], ids) == [5, 6, 5])
        #expect(try eras([second.body, third.body], ids) == [6, 5])
        #expect(try eras([third.body, second.body, first.body], ids) == [5, 6, 5])
        #expect(try eras([], ids) == [])
        // Not needed when there is one era only.
        let opaque = ByteBuffer(bytes: [0x00])
        #expect(try eras([opaque], [ids[0], ids[2]]) == [5])
        #expect(throws: TxSubmission2Error.providerReturnedUnknownTx(index: 1)) {
            try eras([second.body, opaque], ids)
        }
        #expect(throws: TxSubmission2Error.providerReturnedUnknownTx(index: 1)) {
            try eras([second.body, second.body], ids)
        }
    }

    @Test("a provider that returns too many ids is an error")
    func surplusFromProvider() async throws {
        try await ManualPeer.withPeer { connection, peer in
            let mempool = Mempool([(0xaa, 5), (0xbb, 3)], surplus: 1)
            let serve = Task {
                try await failure { try await connection.serveTransactions(provider: mempool) }
            }
            try await peer.waitFor(1, txProtocol)
            try await peer.send(hexBytes("84 00 f5 00 01"), txProtocol)
            #expect(try await serve.value as? TxSubmission2Error
                == .providerReturnedTooMany(count: 2, limit: 1))
        }
    }

    @Test("a reply of any size arrives whole", arguments: [65_527, 65_528, 65_536, 200_000])
    func largeReply(total: Int) async throws {
        // [3, [_ [6, 24(bytes)]]] adds 13 bytes, or 11 below 65,536.
        let size = total < 65_549 ? total - 11 : total - 13
        try await ManualPeer.withPeer { connection, peer in
            let mempool = Mempool([(0xaa, size)])
            let serve = Task { try await connection.serveTransactions(provider: mempool) }
            try await peer.waitFor(1, txProtocol)
            try await peer.send(hexBytes("84 00 f5 00 01"), txProtocol)
            try await peer.waitFor(2, txProtocol)
            try await peer.send(Self.request(Self.id(0xaa)), txProtocol)
            try await eventually {
                peer.received(txProtocol).dropFirst(2).reduce(0) { $0 + $1.count } >= total
            }
            var reply = ByteBuffer(bytes: peer.received(txProtocol).dropFirst(2).joined())
            #expect(reply.readableBytes == total)
            guard case .replyTxs(let txs) = try TxSubmission2Codec().decode(&reply) else {
                Issue.record("not a reply with transactions")
                return
            }
            #expect(txs == [EraTx(era: 6, rawCBOR: ByteBuffer(repeating: 0xaa, count: size))])
            serve.cancel()
            _ = try? await serve.value
        }
    }
}
