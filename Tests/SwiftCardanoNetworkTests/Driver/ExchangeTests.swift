import Foundation
import NIOCore
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoNetwork

private typealias ID = MuxSDU.ProtocolID

private func point(_ slot: UInt64, _ byte: UInt8 = 0xAA) -> SwiftCardanoNetwork.Point {
    .blockPoint(slot: slot, hash: Array(repeating: byte, count: 32))
}

private let accepted: [UInt8] = [0x81, 0x01]
private let rejected = hexBytes("82 02 81 82 06 81 00")

private let startBatch: [UInt8] = [0x81, 0x02]
private let batchDone: [UInt8] = [0x81, 0x05]

/// `[4, 24(body)]`
private func blockMessage(_ body: [UInt8]) throws -> [UInt8] {
    let message = try BlockFetchCodec().encode(
        .block(ByteBuffer(bytes: body)), allocator: ByteBufferAllocator())
    return Array(message.readableBytesView)
}

private func rawTx(_ byte: UInt8) -> RawTransaction {
    RawTransaction(era: .conway, rawCBOR: ByteBuffer(bytes: [byte]))
}

// MARK: - LocalTxSubmission

@Suite("Local submissions share one state") struct LocalSubmissionExchangeTests {

    @Test("a verdict is never given to a later submission", arguments: [true, false])
    func cancelThenSubmit(firstAccepted: Bool) async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            let client = connection.txSubmission
            let first = Task { try await client.submit(rawTx(1)) }
            try await peer.waitFor(1, ID.localTxSubmission)
            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }

            guard case ProtocolError.replyPending? = try await failure({
                try await client.submit(rawTx(2))
            }) else {
                Issue.record("a transaction was sent while a verdict is owed")
                return
            }
            #expect(peer.received(ID.localTxSubmission).count == 1)

            // The late verdict of the first, and then the second's own.
            try await peer.send(firstAccepted ? accepted : rejected, ID.localTxSubmission)
            peer.answer { _ in [firstAccepted ? rejected : accepted] }
            var error: (any Error)?
            do {
                try await retryWhilePending { try await client.submit(rawTx(2)) }
            } catch let thrown {
                error = thrown
            }
            #expect((error is LocalTxSubmissionError) == firstAccepted)
            #expect((error == nil) == !firstAccepted)
        }
    }

    @Test("overlapping submissions are sent one after the other and get their own verdicts")
    func overlapping() async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            // Another value for the same connection.
            let clients = [
                connection.txSubmission,
                LocalTxSubmissionClient(channel: connection.channel, demux: connection.demux),
            ]
            let first = Task { try await clients[0].submit(rawTx(1)) }
            try await peer.waitFor(1, ID.localTxSubmission)
            let second = Task { try await clients[1].submit(rawTx(2)) }
            try await Task.sleep(for: .milliseconds(30))
            #expect(peer.received(ID.localTxSubmission).count == 1)

            try await peer.send(rejected, ID.localTxSubmission)
            await #expect(throws: LocalTxSubmissionError.self) { try await first.value }
            try await peer.waitFor(2, ID.localTxSubmission)
            try await peer.send(accepted, ID.localTxSubmission)
            try await second.value
        }
    }

    @Test("a verdict that nobody asked for is not taken as an answer")
    func unsolicitedVerdict() async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            peer.answer { _ in [accepted, accepted] }
            try await connection.txSubmission.submit(rawTx(1))
            let client = connection.txSubmission
            // The surplus answer can come with the first one or a little later.
            try await eventually { !connection.channel.isActive || peer.received(5).isEmpty }
            try await Task.sleep(for: .milliseconds(50))
            peer.answer { _ in [rejected] }
            #expect(try await failure { try await client.submit(rawTx(2)) } != nil)
            #expect(peer.received(ID.localTxSubmission).count == 1)
        }
    }

    @Test("closing ends the running and the waiting submission")
    func closeEndsBoth() async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            let client = connection.txSubmission
            let calls = (1...2).map { byte in
                Task { try await failure { try await client.submit(rawTx(UInt8(byte))) } }
            }
            try await peer.waitFor(1, ID.localTxSubmission)
            await connection.close()
            for call in calls { #expect(try await call.value != nil) }
        }
    }
}

// MARK: - LocalStateQuery

@Suite("Local state queries leave the protocol idle") struct StateQueryExchangeTests {

    /// Answers acquire, and gives `results` to the queries in turn.
    private static func node(_ results: [[UInt8]]) -> @Sendable (ManualPeer.Message) -> [[UInt8]] {
        let left = Locked(results)
        return { message in
            switch message.payload[1] {
            case 0, 8: return [[0x81, 0x01]]
            case 3: return left.withLock { $0.isEmpty ? [] : [$0.removeFirst()] }
            default: return []
            }
        }
    }

    private let query = LedgerQuery.raw(RawQuery(era: 5, rawCBOR: ByteBuffer(bytes: [0x81, 0x01])))
    private let result = hexBytes("82 04 81 18 2a")

    private func tags(_ peer: ManualPeer) -> [UInt8] {
        peer.received(ID.localStateQuery).map { $0[1] }
    }

    @Test("an era mismatch is a clear error, and the next query works")
    func eraMismatch() async throws {
        let mismatch = hexBytes("82 04 82 82 05 67 42616262616765 82 06 66 436f6e776179")
        try await ManualPeer.withLocalNode { connection, peer in
            peer.answer(Self.node([mismatch, result]))
            let client = connection.stateQuery
            let query = query
            guard case LocalStateQueryError.eraMismatch("Babbage", "Conway")? = try await failure({
                try await client.query(query)
            }) else {
                Issue.record("expected eraMismatch")
                return
            }
            let answer = try await client.query(query)
            #expect(Array(answer.rawCBOR.readableBytesView) == [0x18, 0x2a])
            try await peer.waitFor(6, ID.localStateQuery)
            #expect(tags(peer) == [8, 3, 5, 8, 3, 5])
        }
    }

    @Test("a cancelled query is released before the next one is sent")
    func cancelled() async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            peer.answer(Self.node([]))
            let client = connection.stateQuery
            let query = query
            let first = Task { try await client.query(query) }
            try await peer.waitFor(2, ID.localStateQuery)
            first.cancel()
            await #expect(throws: CancellationError.self) { _ = try await first.value }
            guard case ProtocolError.replyPending? = try await failure({
                try await client.query(query)
            }) else {
                Issue.record("expected replyPending")
                return
            }
            peer.answer(Self.node([result]))
            try await peer.send(hexBytes("82 04 81 18 63"), ID.localStateQuery)
            let answer = try await retryWhilePending { try await client.query(query) }
            #expect(Array(answer.rawCBOR.readableBytesView) == [0x18, 0x2a])
            try await peer.waitFor(6, ID.localStateQuery)
            #expect(tags(peer) == [8, 3, 5, 8, 3, 5])
        }
    }
}

// MARK: - LocalTxMonitor

@Suite("Mempool calls leave the protocol idle") struct MempoolExchangeTests {

    @Test("overlapping and cancelled calls get their own answers")
    func overlapping() async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            let client = connection.txMonitor
            let first = Task { try await client.sizes() }
            try await peer.waitFor(1, ID.localTxMonitor)
            let second = Task { try await client.sizes() }
            // Let the second call take its place behind the first.
            try await Task.sleep(for: .milliseconds(30))
            first.cancel()
            await #expect(throws: CancellationError.self) { _ = try await first.value }
            let count = Locked(0)
            @Sendable func answer(_ payload: [UInt8]) -> [[UInt8]] {
                switch payload[1] {
                case 1: return [hexBytes("82 02 07")]
                case 9:
                    let number = count.withLock { count in
                        count += 1
                        return UInt8(count)
                    }
                    return [hexBytes("82 0a 83 01 02") + [number]]
                default: return []
                }
            }
            peer.answer { answer($0.payload) }
            try await peer.send(hexBytes("82 02 07"), ID.localTxMonitor)
            // The first call's answer was number 1.
            #expect(try await second.value.numberOfTxs == 2)
            #expect(peer.received(ID.localTxMonitor).map { $0[1] }.prefix(6) == [1, 9, 3, 1, 9, 3])
        }
    }
}

// MARK: - BlockFetch

@Suite("BlockFetch answers") struct BlockFetchAnswerTests {

    private func fetch(
        _ peer: ManualPeer, _ connection: NodeToNodeConnection, from: SwiftCardanoNetwork.Point,
        to: SwiftCardanoNetwork.Point
    ) async throws -> (any Error)? {
        let client = connection.blockFetch
        return try await failure { try await client.fetch(from: from, to: to) as [ByteBuffer] }
    }

    @Test("more blocks than the range can hold are refused")
    func surplusBlocks() async throws {
        let block = try blockMessage([0x01])
        try await ManualPeer.withPeer { connection, peer in
            peer.answer { _ in [startBatch] + Array(repeating: block, count: 100) + [batchDone] }
            guard case BlockFetchError.tooManyBlocks(limit: 1)? =
                try await fetch(peer, connection, from: point(5), to: point(5))
            else { Issue.record("expected tooManyBlocks"); return }
            try await peer.waitForDisconnect()
        }
    }

    @Test("the configured limits apply to a range that could hold more")
    func configuredLimits() async throws {
        let block = try blockMessage([UInt8](repeating: 0, count: 1_000))
        let answer = [startBatch] + Array(repeating: block, count: 4) + [batchDone]
        try await ManualPeer.withPeer({ $0.protocol.fetchLimits.maxBlocks = 3 }) { connection, peer in
            peer.answer { _ in answer }
            guard case BlockFetchError.tooManyBlocks(limit: 3)? =
                try await fetch(peer, connection, from: point(1), to: point(1_000))
            else { Issue.record("expected tooManyBlocks"); return }
        }
        try await ManualPeer.withPeer({ $0.protocol.fetchLimits.maxBytes = 3_500 }) { connection, peer in
            peer.answer { _ in answer }
            guard case BlockFetchError.batchTooLarge(limit: 3_500)? =
                try await fetch(peer, connection, from: point(1), to: point(1_000))
            else { Issue.record("expected batchTooLarge"); return }
        }
        try await ManualPeer.withPeer({ $0.protocol.fetchLimits.maxBlocks = 4 }) { connection, peer in
            peer.answer { _ in answer }
            let error = try await fetch(peer, connection, from: point(1), to: point(1_000))
            #expect(error == nil)
        }
    }

    @Test("the bound of a range")
    func bound() {
        #expect(BlockFetchClient.blockCountBound(from: point(5), to: point(5)) == 1)
        #expect(BlockFetchClient.blockCountBound(from: point(9), to: point(5)) == 0)
        #expect(BlockFetchClient.blockCountBound(from: point(0), to: point(21_600)) >= 21_602)
        #expect(BlockFetchClient.blockCountBound(from: .origin, to: point(.max)) == .max)
    }

    @Test("a batch without blocks is an empty batch")
    func emptyBatch() async throws {
        try await ManualPeer.withPeer { connection, peer in
            peer.answer { _ in [startBatch, batchDone] }
            guard case BlockFetchError.emptyBatch? =
                try await fetch(peer, connection, from: point(1), to: point(1))
            else { Issue.record("expected emptyBatch"); return }
        }
    }

    @Test("the blocks of a cancelled fetch are not given to the next one")
    func cancelThenFetch() async throws {
        let blocks = try [[0x01], [0x02]].map(blockMessage)
        try await ManualPeer.withPeer { connection, peer in
            let client = connection.blockFetch
            let first = Task { try await client.fetch(from: point(1), to: point(9)) as [ByteBuffer] }
            try await peer.waitFor(1, ID.blockFetch)
            first.cancel()
            await #expect(throws: CancellationError.self) { _ = try await first.value }
            peer.answer { _ in [startBatch, blocks[1], batchDone] }
            for part in [startBatch, blocks[0], batchDone] { try await peer.send(part, ID.blockFetch) }
            let second = try await retryWhilePending {
                try await client.fetch(from: point(20), to: point(20)) as [ByteBuffer]
            }
            #expect(second.map { Array($0.readableBytesView) } == [[0x02]])
        }
    }

    // MARK: Checks of the typed answer

    /// The point of a recorded block.
    private func location(_ block: RecordedBlock) throws -> SwiftCardanoNetwork.Point {
        let block = try #require(try EraBlock.fromBlockCBOR(
            data: Data(content(block)), era: block.eraIndex).block)
        return .blockPoint(slot: UInt64(block.header.headerBody.slot), hash: Array(try block.hash()))
    }

    /// The block without the era tag around it. A Byron block keeps the number
    /// that tells the two Byron forms apart.
    private func content(_ block: RecordedBlock) -> [UInt8] {
        block.eraIndex == 0 ? block.bytes : Array(block.bytes[2...])
    }

    /// The answer with a recorded block, as a node sends it.
    private func message(_ block: RecordedBlock) throws -> [UInt8] { try blockMessage(block.bytes) }

    private func typedFetch(
        _ blocks: [[UInt8]], from: SwiftCardanoNetwork.Point, to: SwiftCardanoNetwork.Point
    ) async throws -> (any Error)? {
        let peer = try await ManualPeer()
        peer.answer { _ in [startBatch] + blocks + [batchDone] }
        let connection = try await CardanoNode.connectToNode(config: peer.configuration)
        let error = try await failure {
            let blocks: [EraBlock] = try await connection.fetch(from: from, to: to)
            #expect(blocks.count == 1)
        }
        await connection.close()
        await peer.stop()
        return error
    }

    @Test("the block that was asked for is returned",
        arguments: [RecordedBlock.shelley, .mary, .alonzo, .babbage, .conway])
    func genuineBlock(block: RecordedBlock) async throws {
        let point = try location(block)
        let answer = try message(block)
        #expect(try await typedFetch([answer], from: point, to: point) == nil)
        #expect(try await typedFetch([answer], from: .origin, to: point) == nil)
    }

    @Test("another block is refused")
    func otherBlock() async throws {
        let wanted = try location(.conway)
        let answer = try message(RecordedBlock.babbage)
        guard case BlockFetchError.unexpectedBlock(index: 0)? =
            try await typedFetch([answer], from: wanted, to: wanted)
        else { Issue.record("expected unexpectedBlock"); return }
    }

    @Test("blocks that do not follow each other are refused")
    func unlinkedBlocks() async throws {
        let answers = try [RecordedBlock.babbage, .conway].map { try message($0) }
        guard case BlockFetchError.unexpectedBlock(index: 1)? =
            try await typedFetch(answers, from: try location(.babbage), to: try location(.conway))
        else { Issue.record("expected unexpectedBlock"); return }
    }

    @Test("a genuine header over another body is refused")
    func swappedBody() async throws {
        // Both are arrays of five parts: the header of one, the rest of the other.
        func parts(_ block: RecordedBlock) throws -> [ByteBuffer] {
            var buffer = ByteBuffer(bytes: content(block))
            return try CBORLite.readArray(from: &buffer) { try CBORLite.readValueBuffer(from: &$0) }
        }
        let wanted = try location(.conway)
        var forged: [UInt8] = [0x82, 0x07, 0x85]
        for part in try [parts(.conway)[0]] + parts(.conwayLargeIntegers)[1...] {
            forged += Array(part.readableBytesView)
        }
        guard case BlockFetchError.invalidBody(index: 0)? =
            try await typedFetch([try blockMessage(forged)], from: wanted, to: wanted)
        else { Issue.record("expected invalidBody"); return }
    }

    @Test("a Byron block is compared with the point, whatever its epoch")
    func byronBlock() async throws {
        let content = content(.byronMain)
        guard case .byron(let block) = try EraBlock.fromBlockCBOR(data: Data(content), era: 0) else {
            Issue.record("not a Byron block")
            return
        }
        let slot = block.header.absoluteSlot()
        let hash = Array(try block.hash())
        let answer = try message(.byronMain)
        let point = SwiftCardanoNetwork.Point.blockPoint(slot: slot, hash: hash)
        #expect(try await typedFetch([answer], from: point, to: point) == nil)
        let wrong = SwiftCardanoNetwork.Point.blockPoint(slot: slot + 1, hash: hash)
        guard case BlockFetchError.unexpectedBlock? =
            try await typedFetch([answer], from: wrong, to: wrong)
        else { Issue.record("expected unexpectedBlock"); return }
    }

    @Test("a Byron epoch that does not fit in a slot number does not stop the app")
    func hugeByronEpoch() async throws {
        // Give the epoch of the boundary block's header the largest value.
        var buffer = ByteBuffer(bytes: content(.byronBoundary))
        func slice(_ buffer: inout ByteBuffer) throws -> [ByteBuffer] {
            try CBORLite.readArray(from: &buffer) { try CBORLite.readValueBuffer(from: &$0) }
        }
        func join(_ parts: [ByteBuffer]) -> ByteBuffer {
            var out = ByteBuffer()
            CBORLite.writeArrayHeader(count: parts.count, into: &out)
            for var part in parts { out.writeBuffer(&part) }
            return out
        }
        var block = try slice(&buffer)
        var content = try slice(&block[1])
        var header = try slice(&content[0])
        var consensus = try slice(&header[3])
        consensus[0] = ByteBuffer(hex: "1b ffffffffffffffff")
        header[3] = join(consensus)
        content[0] = join(header)
        block[1] = join(content)
        let answer = try blockMessage(Array(join(block).readableBytesView))
        guard case BlockFetchError.unexpectedBlock(index: 0)? =
            try await typedFetch([answer], from: point(1), to: point(1))
        else { Issue.record("expected unexpectedBlock"); return }
    }
}

// MARK: - ChainSync

@Suite("ChainSync follow on demand") struct FollowTests {

    private let tip = "82 82 08 5820 cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc 01"

    private func rollBackward(_ slot: UInt8) -> [UInt8] {
        hexBytes("83 03 82") + [slot] + [0x58, 0x20] + Array(repeating: 0xAA, count: 32) + hexBytes(tip)
    }

    private func requests(_ peer: ManualPeer) -> Int {
        peer.received(ID.chainSync).filter { $0 == [0x81, 0x00] }.count
    }

    private func slots(_ event: ChainEvent?) -> UInt64? {
        guard case .rollBackward(let point, _)? = event else { return nil }
        return point.slot
    }

    @Test("nothing is requested before the app wants it")
    func demand() async throws {
        let answer = rollBackward(1)
        try await ManualPeer.withPeer { connection, peer in
            peer.answer { _ in [answer] }
            let raw: AsyncThrowingStream<ChainEvent, Error> = connection.chainSync.follow()
            let typed: AsyncThrowingStream<EraHeaderEvent, Error> = connection.follow()
            try await Task.sleep(for: .milliseconds(50))
            #expect(requests(peer) == 0)

            var iterator = typed.makeAsyncIterator()
            for count in 1...3 {
                _ = try await iterator.next()
                try await Task.sleep(for: .milliseconds(20))
                #expect(requests(peer) == count)
            }
            var other = raw.makeAsyncIterator()
            _ = try await other.next()
            #expect(requests(peer) == 4)
            await #expect(throws: ChainSyncError.self) { _ = try await iterator.next() }
        }
    }

    @Test("an event that comes after a cancellation goes to the next follow")
    func keepsUnreadEvent() async throws {
        try await ManualPeer.withPeer { connection, peer in
            let client = connection.chainSync
            let first = Task {
                var iterator = (client.follow() as AsyncThrowingStream<ChainEvent, Error>).makeAsyncIterator()
                return try await iterator.next()
            }
            try await peer.waitFor(1, ID.chainSync)
            first.cancel()
            #expect(try await first.value == nil)

            try await peer.send(rollBackward(1), ID.chainSync)
            let later = [rollBackward(2)]
            peer.answer { _ in later }
            var iterator = (client.follow() as AsyncThrowingStream<ChainEvent, Error>).makeAsyncIterator()
            #expect(slots(try await iterator.next()) == 1)
            #expect(slots(try await iterator.next()) == 2)
        }
    }

    @Test("only an offered intersection is accepted")
    func intersection() async throws {
        let tip = tip
        let event = rollBackward(9)
        func run(found: UInt8) async throws -> (error: (any Error)?, requests: Int) {
            let peer = try await ManualPeer()
            let answer = hexBytes("83 05 82") + [found] + [0x58, 0x20]
                + Array(repeating: 0xAA, count: 32) + hexBytes(tip)
            peer.answer { $0.payload[1] == 4 ? [answer] : [event] }
            let connection = try await CardanoNode.connectToNode(config: peer.configuration)
            let error = try await failure {
                let stream: AsyncThrowingStream<ChainEvent, Error> =
                    connection.chainSync.follow(from: [point(5)])
                for try await _ in stream { break }
            }
            let count = requests(peer)
            await connection.close()
            await peer.stop()
            return (error, count)
        }
        let foreign = try await run(found: 7)
        guard case ChainSyncError.unexpectedIntersection(point(7))? = foreign.error else {
            Issue.record("got \(String(describing: foreign.error))")
            return
        }
        #expect(foreign.requests == 0)
        let offered = try await run(found: 5)
        #expect(offered.error == nil)
        #expect(offered.requests == 1)
    }

    @Test("a cancelled task ends its loop without an error")
    func cancellationEndsLoop() async throws {
        try await ManualPeer.withPeer { connection, peer in
            let client = connection.chainSync
            let loop = Task {
                for try await _ in client.follow() as AsyncThrowingStream<ChainEvent, Error> {}
                return true
            }
            try await peer.waitFor(1, ID.chainSync)
            loop.cancel()
            #expect(try await loop.value)
        }
    }
}

// MARK: - Outbound segments

@Suite("Outbound segmentation") struct OutboundSegmentationTests {

    @Test("a message of any size arrives whole",
        arguments: [0, 1, 12_288, 12_289, 65_527, 65_528, 65_535, 65_536, 200_000])
    func arrivesWhole(size: Int) async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            let payload = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }
            try await connection.channel.writeMessage(
                ByteBuffer(bytes: payload), protocolID: ID.localTxSubmission).get()
            try await eventually {
                peer.received(ID.localTxSubmission).reduce(0) { $0 + $1.count } >= size
            }
            let segments = peer.received(ID.localTxSubmission)
            #expect(segments.flatMap { $0 } == payload)
            #expect(segments.allSatisfy { !$0.isEmpty && $0.count <= 12_288 })
        }
    }

    @Test("a large transaction can be submitted")
    func largeSubmission() async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            peer.answer { $0.payload.count < 12_288 ? [accepted] : [] }
            let body = ByteBuffer(repeating: 0, count: 100_000)
            try await connection.txSubmission.submit(RawTransaction(era: .conway, rawCBOR: body))
            #expect(peer.received(ID.localTxSubmission).count == 9)
        }
    }
}
