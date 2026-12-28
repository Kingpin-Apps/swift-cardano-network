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
            #expect(try await peer.waitFor(6, ID.localTxMonitor).map { $0[1] } == [1, 9, 3, 1, 9, 3])
        }
    }

    @Test("a cancelled snapshot does not read the rest of the mempool")
    func cancelledSnapshot() async throws {
        try await ManualPeer.withLocalNode { connection, peer in
            let client = connection.txMonitor
            peer.answer { $0.payload[1] == 1 ? [hexBytes("82 02 07")] : [] }
            let snapshot = Task { try await client.snapshot().txs.count }
            try await peer.waitFor(2, ID.localTxMonitor)
            snapshot.cancel()
            await #expect(throws: CancellationError.self) { _ = try await snapshot.value }
            // A mempool without end.
            peer.answer { $0.payload[1] == 5 ? [hexBytes("82 06 82 06 d8 18 41 00")] : [] }
            try await peer.send(hexBytes("82 06 82 06 d8 18 41 00"), ID.localTxMonitor)
            #expect(try await peer.waitFor(3, ID.localTxMonitor).map { $0[1] } == [1, 5, 3])
            #expect(!peer.isDisconnected)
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
            try await fetchesAgain(connection, peer)
        }
        try await ManualPeer.withPeer({ $0.protocol.fetchLimits.maxBytes = 3_500 }) { connection, peer in
            peer.answer { _ in answer }
            guard case BlockFetchError.batchTooLarge(limit: 3_500)? =
                try await fetch(peer, connection, from: point(1), to: point(1_000))
            else { Issue.record("expected batchTooLarge"); return }
            try await fetchesAgain(connection, peer)
        }
        try await ManualPeer.withPeer({ $0.protocol.fetchLimits.maxBlocks = 4 }) { connection, peer in
            peer.answer { _ in answer }
            let error = try await fetch(peer, connection, from: point(1), to: point(1_000))
            #expect(error == nil)
        }
    }

    /// The connection is still in step after a call that passed a limit.
    private func fetchesAgain(_ connection: NodeToNodeConnection, _ peer: ManualPeer) async throws {
        let block = try blockMessage([0x07])
        peer.answer { _ in [startBatch, block, batchDone] }
        let blocks = try await retryWhilePending {
            try await connection.blockFetch.fetch(from: point(5), to: point(5)) as [ByteBuffer]
        }
        #expect(blocks.map { Array($0.readableBytesView) } == [[0x07]])
        #expect(!peer.isDisconnected)
    }

    @Test("a call that passed a limit throws at once, and the rest of its batch is bounded")
    func discardingIsBounded() async throws {
        let block = try blockMessage([UInt8](repeating: 0, count: 1_000))
        try await ManualPeer.withPeer({
            $0.protocol.fetchLimits.maxBlocks = 2
            $0.protocol.fetchLimits.maxDiscardedBytes = 9_000
        }) { connection, peer in
            // No end of the batch: the error must not wait for it.
            peer.answer { _ in [startBatch] + Array(repeating: block, count: 7) }
            guard case BlockFetchError.tooManyBlocks(limit: 2)? =
                try await fetch(peer, connection, from: point(1), to: point(1_000))
            else { Issue.record("expected tooManyBlocks"); return }
            try await Task.sleep(for: .milliseconds(50))
            #expect(!peer.isDisconnected)
            for _ in 0..<3 { try? await peer.send(block, ID.blockFetch) }
            try await peer.waitForDisconnect()
        }
    }

    @Test("the rest of a batch is bounded also when its blocks are empty")
    func discardingEmptyBlocksIsBounded() async throws {
        let block = try blockMessage([])
        try await ManualPeer.withPeer({
            $0.protocol.fetchLimits.maxBlocks = 2
            $0.protocol.fetchLimits.maxDiscardedBytes = 9_000
        }) { connection, peer in
            peer.answer { _ in [startBatch] + Array(repeating: block, count: 20) }
            guard case BlockFetchError.tooManyBlocks(limit: 2)? =
                try await fetch(peer, connection, from: point(1), to: point(1_000))
            else { Issue.record("expected tooManyBlocks"); return }
            try await peer.waitForDisconnect()
        }
    }

    @Test("the bound of a range")
    func bound() {
        #expect(BlockFetchClient.blockCountBound(from: point(5), to: point(5)) == 1)
        #expect(BlockFetchClient.blockCountBound(from: point(9), to: point(5)) == 0)
        #expect(BlockFetchClient.blockCountBound(from: point(0), to: point(21_600)) >= 21_602)
        // A dense Byron chain with epochs of 10 slots.
        #expect(BlockFetchClient.blockCountBound(from: point(0), to: point(100)) >= 112)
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

    @Test("a Byron block is compared by its hash, because the epoch length is not known")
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
        // The same block in a network with other epochs.
        let elsewhere = SwiftCardanoNetwork.Point.blockPoint(slot: slot / 10, hash: hash)
        #expect(try await typedFetch([answer], from: elsewhere, to: elsewhere) == nil)
        let wrong = SwiftCardanoNetwork.Point.blockPoint(slot: slot, hash: hash.reversed())
        guard case BlockFetchError.unexpectedBlock? =
            try await typedFetch([answer], from: wrong, to: wrong)
        else { Issue.record("expected unexpectedBlock"); return }
    }

    @Test("a genuine Byron header over another body is refused")
    func swappedByronBody() async throws {
        // Mainnet block in slot 43191, with one transaction.
        let content = try #require(Data(hexString:
            "820183851a2d964a095820b5bdd15fbfbe7f618d2b7db0b20632658466b1b17654e9a8b865ec0e9fdccd4e8483015820c2c4" +
            "4f1f28599c08c6c1da0e375dc995d2b686c445b19110fa96ca68dfb2880e5820314b3c77650d6eba459864966dbcda18c438" +
            "ee21bdd7e6b3272bf1e6b241d75d83025820d36a2619a672494604e11bb447cbcf5231e9f2ba25c2169177edc941bd50ad6c" +
            "5820d36a2619a672494604e11bb447cbcf5231e9f2ba25c2169177edc941bd50ad6c5820afc0da64183bf2664f3d4eec7238" +
            "d524ba607faeeab24fc100eb861dba69971b58204e66280cd94d591072349bec0a3090a53aa945562efb6d08d56e53654b0e" +
            "4098848201195457584026566e86fc6b9b177c8480e275b2b112b573f6d073f9deea53b8d99c4ed976b335b2b3842f0e3800" +
            "01f090bc923caa9691ed9115e286da9421e2745c7acc87f18119a89f8202828400584026566e86fc6b9b177c8480e275b2b1" +
            "12b573f6d073f9deea53b8d99c4ed976b335b2b3842f0e380001f090bc923caa9691ed9115e286da9421e2745c7acc87f158" +
            "40f14f712dc600d793052d4842d50cefa4e65884ea6cf83707079eb8ce302efc85dae922d5eb3838d2b91784f04824d26767" +
            "bfb65bd36a36e74fec46d09d98858d58408ab43e904b06e799c1817c5ced4f3a7bbe15cdbf422dea9d2d5dc2c6105ce2f4d4" +
            "c71e5d4779f6c44b770a133636109949e1f7786acb5a732bcdea0470fea4065840cfd641e91f908471af31762e7124147e8d" +
            "3b27036d436f24d785de7330ebe33c03dae5ec27eb2944a82545fbcc30016737ba7696fb5e3fcaf8963ea12dbb8709848300" +
            "0000826a63617264616e6f2d736c01a058204ba92aa320c60acc9ad7b9a64f2eda55c4d2ec28e604faf186708b4f0c4e8edf" +
            "849f82839f8200d81858248258200ca95f3bb516e3fa36b3c5ce18316a3d197b4faf2e36635baecae47e8a714b8d00ff9f82" +
            "82d818584283581caca526063940ef762c899b92f20134264a43c5ab36d46cc6d36540d1a101581e581c2729cbfd641133bd" +
            "0633ff422b246fa0d95cc2bef293d39adf3fd22b001aa25f5bd41b0000021a9f3ab0c28282d818584283581ce0751a974c40" +
            "abdac7e71ee5b09d12b0591b1f4ecab73062ac8f96caa101581e581cca3e553c9c63c531002ff143535ea35088673bf86d25" +
            "026baf12db3e001afdf29bac1a02625a00ffa0818200d81858858258408b9397dce473d3f296ad24e24e48795a495ad2f160" +
            "2896e913fdc7e55e55e21f6fa53491a197e86428c86fadc0253ddec8d88bee623d474632603633643b26eb5840555e2f86fd" +
            "803d1ed5bb3a3bc7f08dd82896744c4a0d99ce7b61f696ef632b12f6d8bd4787fcfe27de2bb7b1127fb1646d8d2f26755b41" +
            "86f605210709016709ff8302a0d90102809fff82809fff81a0"))
        guard case .byron(.bft(var block)) = try EraBlock.fromBlockCBOR(data: content, era: 0) else {
            Issue.record("not a regular Byron block")
            return
        }
        let point = SwiftCardanoNetwork.Point.blockPoint(
            slot: block.absoluteSlot(), hash: Array(try block.hash()))
        #expect(try await typedFetch([try blockMessage(Array(content))], from: point, to: point) == nil)

        block.body?.transactions = []
        let forged = Array(try ByronBlock.bft(block).toCBORData())
        guard case BlockFetchError.invalidBody(index: 0)? =
            try await typedFetch([try blockMessage(forged)], from: point, to: point)
        else { Issue.record("expected invalidBody"); return }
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
