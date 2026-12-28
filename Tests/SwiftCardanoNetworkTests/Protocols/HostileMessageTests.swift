import NIOCore
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoNetwork

private func decode<Codec: ProtocolCodec>(_ codec: Codec, _ hex: String) throws -> Codec.Message {
    var buf = ByteBuffer(hex: hex)
    let message = try codec.decode(&buf)
    #expect(buf.readableBytes == 0, "The codec left bytes of its message in the buffer")
    return message
}

/// Expect an error on which the protocol driver does not wait for more bytes.
private func expectRefused<Codec: ProtocolCodec>(
    _ codec: Codec, _ hex: String, sourceLocation: SourceLocation = #_sourceLocation
) {
    var buf = ByteBuffer(hex: hex)
    do {
        let message = try codec.decode(&buf)
        Issue.record("Decoded \(message) from \(hex.prefix(60))", sourceLocation: sourceLocation)
    } catch CBORError.truncated {
        Issue.record("\(hex.prefix(60)) reads as unfinished", sourceLocation: sourceLocation)
    } catch {}
}

/// The first event of a chain follower.
private func firstEvent(_ client: ChainSyncClient) async throws -> ChainEvent? {
    let stream: AsyncThrowingStream<ChainEvent, Error> = client.follow()
    return try await stream.first { _ in true }
}

// MARK: - Codecs

@Suite("Codecs refuse hostile messages")
struct HostileMessageCodecTests {

    @Test("Handshake: a number too large for its field throws", arguments: [
        "83 01 1a00010000 84 01 f4 00 f4",  // version
        "83 01 0e 84 1b0000000100000000 f4 00 f4",  // network magic
        "83 01 0e 84 01 f4 190100 f4",  // peer sharing
        "82 02 82 00 81 1a00010000",  // version in a refusal
        "82 02 83 01 1a00010000 60",
        "82 02 83 02 1a00010000 60",
        "82 00 a1 1a00010000 84 01 f4 00 f4",  // version table
        "82 03 a1 1a00010000 84 01 f4 00 f4",
    ])
    func handshake(hex: String) {
        #expect(throws: HandshakeError.self) {
            try decode(HandshakeCodec(mode: .nodeToNode), hex)
        }
        #expect(throws: HandshakeError.self) {
            try decode(HandshakeQueryCodec(mode: .nodeToNode), hex)
        }
    }

    @Test("Handshake node-to-client: a network magic above 32 bits throws", arguments: [
        "83 01 198010 82 1b0000000100000000 f4", "83 01 19800e 1b0000000100000000",
    ])
    func clientHandshake(hex: String) {
        #expect(throws: HandshakeError.self) {
            try decode(HandshakeCodec(mode: .nodeToClient), hex)
        }
    }

    @Test("Handshake: the largest values that fit are read")
    func handshakeLargestValues() throws {
        let message = try decode(
            HandshakeCodec(mode: .nodeToNode), "83 01 19ffff 84 1affffffff f4 18ff f4")
        guard
            case .acceptVersion(.max, .nodeToNode(.max, false, UInt8.max, false)) = message
        else {
            Issue.record("Unexpected message \(message)")
            return
        }
    }

    @Test("KeepAlive: a cookie above 16 bits throws, and 65,535 is read")
    func keepAlive() throws {
        expectRefused(KeepAliveCodec(), "82 00 1a00010000")
        expectRefused(KeepAliveCodec(), "82 01 1a00010000")
        guard case .keepAliveResponse(.max) = try decode(KeepAliveCodec(), "82 01 19ffff") else {
            Issue.record("The largest cookie was not read")
            return
        }
    }

    @Test("Node-to-client codecs: a number too large for its field throws")
    func clientCodecs() {
        expectRefused(LocalTxSubmissionCodec(), "82 02 82 1a00010000 40")
        expectRefused(LocalTxSubmissionCodec(), "82 02 81 82 1a00010000 00")
        expectRefused(LocalStateQueryCodec(), "82 03 82 00 82 00 82 1a00010000 81 00")
        expectRefused(LocalTxMonitorCodec(), "83 0c 1b0000000100000000 a0")
    }

    @Test("An outer array count of 2^63 or more throws in every codec")
    func outerCount() {
        for hex in ["9b8000000000000000", "9bffffffffffffffff"] {
            expectRefused(ChainSyncCodec(), hex)
            expectRefused(BlockFetchCodec(), hex)
            expectRefused(KeepAliveCodec(), hex)
            expectRefused(PeerSharingCodec(), hex)
            expectRefused(TxSubmission2Codec(), hex)
            expectRefused(LocalStateQueryCodec(), hex)
            expectRefused(LocalTxMonitorCodec(), hex)
            expectRefused(LocalTxSubmissionCodec(), hex)
        }
    }

    @Test("A block length of 2^63 or more throws")
    func blockLength() {
        expectRefused(BlockFetchCodec(), "82 04 5bffffffffffffffff")
        expectRefused(BlockFetchCodec(), "82 04 d818 5b8000000000000000")
        expectRefused(ChainSyncCodec(), "83 02 82 01 d818 5b8000000000000000")
        expectRefused(ChainSyncCodec(), "83 02 d818 5b8000000000000000")
    }

    @Test("An unfinished block asks for more bytes")
    func unfinishedBlock() {
        for hex in ["82 04 d818 5b7fffffffffffffff 00", "82 04 d818 5900ff 00"] {
            #expect(throws: CBORError.truncated) { try decode(BlockFetchCodec(), hex) }
        }
    }

    @Test("A list count of 2^44 does not reserve memory")
    func hugeListCount() {
        #expect(throws: CBORError.truncated) {
            try decode(PeerSharingCodec(), "82 01 9b0000100000000000")
        }
        #expect(throws: CBORError.truncated) {
            try decode(ChainSyncCodec(), "82 04 9b0000100000000000")
        }
        #expect(throws: CBORError.truncated) {
            try decode(LocalTxMonitorCodec(), "83 0c 00 bb0000100000000000")
        }
    }

    @Test("ChainSync: a header nested too deep throws, and a plain one is read")
    func nestedHeader() throws {
        let tip = "82 80 00"
        let nest = { String(repeating: "81", count: $0) + "00" }
        expectRefused(ChainSyncCodec(), "83 02 82 06" + nest(12_280) + tip)
        expectRefused(ChainSyncCodec(), "83 02 82 06" + String(repeating: "81", count: 12_284))
        _ = try decode(ChainSyncCodec(), "83 02 82 06" + nest(64) + tip)
        _ = try decode(
            ChainSyncCodec(), "83 02 82 06 992ee0" + String(repeating: "00", count: 12_000) + tip)
    }

    @Test("ChainSync: a full block may nest as deep as its transactions")
    func nestedBlock() throws {
        let block = "82 07" + String(repeating: "81", count: 12_280) + "00"
        let length = String(hexBytes(block).count, radix: 16)
        let message = try decode(ChainSyncCodec(), "83 02 d818 59" + length + block + "82 80 00")
        guard case .rollForward = message else {
            Issue.record("Unexpected message \(message)")
            return
        }
    }

    @Test("A tag other than 24 around a block or header throws")
    func unknownTag() {
        expectRefused(BlockFetchCodec(), "82 04" + String(repeating: "c1", count: 12_280) + "40")
        expectRefused(BlockFetchCodec(), "82 04 c1 40")
        expectRefused(ChainSyncCodec(), "83 02 c1 40 82 80 00")
        expectRefused(ChainSyncCodec(), "83 02 dbffffffffffffffff 40 82 80 00")
        expectRefused(ChainSyncCodec(), "83 02 82 06 c1 40 82 80 00")
    }

    @Test("ChainSync: a block cut off inside its byte string is not waited for")
    func blockCutOff() {
        expectRefused(ChainSyncCodec(), "83 02 d818 44 82 07 82 00 82 80 00")
    }

    @Test("ChainSync: indefinite and definite messages read alike")
    func indefiniteChainSync() throws {
        for hex in ["81 01", "9f 01 ff"] {
            guard case .awaitReply = try decode(ChainSyncCodec(), hex) else {
                Issue.record("\(hex) is not awaitReply")
                return
            }
        }
        for hex in ["82 04 82 80 82 05 41 aa", "9f 04 9f 9f ff 9f 05 41 aa ff ff ff"] {
            guard case .findIntersect(let points) = try decode(ChainSyncCodec(), hex) else {
                Issue.record("\(hex) is not findIntersect")
                return
            }
            #expect(points == [.origin, .blockPoint(slot: 5, hash: [0xAA])])
        }
        // The break of a list or a message can be in a later segment.
        for hex in ["9f 01", "82 04 9f 80", "83 03 80 9f 80 00"] {
            #expect(throws: CBORError.truncated) { try decode(ChainSyncCodec(), hex) }
        }
    }

    @Test("LocalTxMonitor: measures are read from a map of either form")
    func measures() throws {
        for hex in ["83 0c 00 a1 61 61 82 01 02", "83 0c 00 bf 61 61 82 01 02 ff"] {
            guard
                case .replyGetMeasures(0, let measures) = try decode(LocalTxMonitorCodec(), hex)
            else {
                Issue.record("\(hex) is not a measures reply")
                return
            }
            #expect(measures.map(\.key) == ["a"])
            #expect(measures.map(\.current) == [1])
            #expect(measures.map(\.capacity) == [2])
        }
        expectRefused(LocalTxMonitorCodec(), "83 0c 00 a1 61 61 82 1b8000000000000000 02")
    }
}

// MARK: - Through a connection

@Suite("Public calls survive hostile messages")
struct HostileMessageConnectionTests {

    @Test("connectToNode throws for an oversized version, magic or peer sharing value", arguments: [
        "83 01 1a00010000 84 01 f4 00 f4",
        "83 01 0e 84 1b0000000100000000 f4 00 f4",
        "83 01 0e 84 01 f4 190100 f4",
        "82 02 82 00 81 1a00010000",
    ])
    func handshake(hex: String) async throws {
        await #expect(throws: (any Error).self) {
            try await ScriptedNode.withPeer(
                handshake: hexBytes(hex), script: { _, _ in [] }
            ) { _, _ in }
        }
    }

    @Test("queryNodeVersions throws for an oversized version")
    func versionQuery() async throws {
        let node = try await ScriptedNode(
            handshake: hexBytes("82 03 a1 1a00010000 84 01 f4 00 f4"), script: { _, _ in [] })
        await #expect(throws: (any Error).self) {
            try await CardanoNode.queryNodeVersions(config: node.configuration)
        }
        await node.stop()
    }

    @Test("keepAlive throws for an oversized cookie")
    func keepAlive() async throws {
        await #expect(throws: (any Error).self) {
            try await ScriptedNode.withPeer(
                script: { _, _ in [hexBytes("82 01 1a00010000")] }
            ) { peer, _ in _ = try await peer.keepAlive() }
        }
    }

    @Test("BlockFetch throws for an oversized block length")
    func blockFetch() async throws {
        let answers = [hexBytes("81 02"), hexBytes("82 04 5bffffffffffffffff")]
        await #expect(throws: CBORError.lengthOutOfRange(.max)) {
            try await ScriptedNode.withPeer(script: { _, _ in answers }) { peer, _ in
                let _: [ByteBuffer] = try await peer.blockFetch.fetch(from: .origin, to: .origin)
            }
        }
    }

    @Test("ChainSync throws for a header nested too deep")
    func nestedHeader() async throws {
        // Complete, because the codec reads only whole messages.
        let payload = hexBytes("83 02 82 06") + [UInt8](repeating: 0x81, count: 12_284)
            + hexBytes("00 82 80 00")
        await #expect(throws: CBORError.nestingTooDeep(limit: 64)) {
            try await ScriptedNode.withPeer(script: { _, _ in [payload] }) { peer, _ in
                _ = try await firstEvent(peer.chainSync)
            }
        }
    }

    @Test("ChainSync reads a header with an integer of 2^63")
    func largeHeaderInteger() async throws {
        let payload = hexBytes("83 02 82 06 1b8000000000000000 82 80 00")
        let event = try await ScriptedNode.withPeer(script: { _, _ in [payload] }) { peer, _ in
            try await firstEvent(peer.chainSync)
        }
        guard case .rollForward(let block, _) = event else {
            Issue.record("Unexpected event \(String(describing: event))")
            return
        }
        #expect(Array(block.rawCBOR.readableBytesView) == hexBytes("1b8000000000000000"))
    }

    @Test("Node-to-client ChainSync delivers a block with integers of 2^63 and more")
    func largeBlockIntegers() async throws {
        let recorded = RecordedBlock.conwayLargeIntegers.bytes
        var payload = ByteBuffer(hex: "83 02 d818")
        CBORLite.writeByteString(recorded, into: &payload)
        payload.writeBytes(hexBytes("82 80 00"))
        let message = Array(payload.readableBytesView)

        let event = try await ScriptedNode.withClient(script: { _, _ in [message] }) { client, _ in
            try await firstEvent(client.chainSync)
        }
        guard case .rollForward(let block, _) = event else {
            Issue.record("Unexpected event \(String(describing: event))")
            return
        }
        #expect(Array(block.rawCBOR.readableBytesView) == Array(recorded.dropFirst(2)))
    }
}

// MARK: - UTxO

@Suite("UTxO answers in every form the ledger writes")
struct UTxOAnswerTests {

    /// `count` entries of a UTxO map, each with 1 ada.
    private func entries(_ count: Int) -> [UInt8] {
        (0..<count).flatMap { entry(index: UInt8($0), value: "1a000f4240") }
    }

    /// One entry of a UTxO map, with `value` as the CBOR of the output's value.
    private func entry(index: UInt8, value: String) -> [UInt8] {
        let transactionID = String(repeating: "ab", count: 32)
        let address = "61" + String(repeating: "11", count: 28)
        let input = hexBytes("82 5820 \(transactionID)") + [0x18, index]
        return input + hexBytes("82 581d \(address) \(value)")
    }

    @Test("queryUTxO reads maps of definite and indefinite length", arguments: [
        (23, "b7", ""), (24, "b818", ""), (24, "bf", "ff"), (0, "bf", "ff"),
    ])
    func bothForms(count: Int, head: String, end: String) async throws {
        let answer = hexBytes(head) + entries(count) + hexBytes(end)
        let utxos = try await ScriptedNode.withClient(
            script: ScriptedNode.ledgerState(answer)
        ) { client, _ in try await client.stateQuery.queryUTxO(for: [] as [Address]) }
        #expect(utxos.count == count)
        #expect(Set(utxos.map(\.input.index)).count == count)
        #expect(utxos.allSatisfy { $0.output.amount.coin == 1_000_000 })
    }

    @Test("queryUTxO reads a token amount above Int64", arguments: [
        ("1b8000000000000000", UInt64(1) << 63), ("1bffffffffffffffff", UInt64.max),
        ("1b7fffffffffffffff", UInt64(Int64.max)),
    ])
    func largeTokenAmount(hex: String, amount: UInt64) async throws {
        let policy = String(repeating: "22", count: 28)
        let value = "82 1a000f4240 a1 581c \(policy) a1 41 61 \(hex)"
        let answer = hexBytes("a1") + entry(index: 0, value: value)
        let utxos = try await ScriptedNode.withClient(
            script: ScriptedNode.ledgerState(answer)
        ) { client, _ in try await client.stateQuery.queryUTxO(for: [] as [Address]) }
        let output = try #require(utxos.first?.output)
        #expect("\(output.amount.multiAsset)".contains("\(amount)"))
    }

    @Test("A UTxO count the answer cannot hold throws")
    func hugeCount() {
        for count in ["0000100000000000", "8000000000000000"] {
            let result = RawResult(era: 6, rawCBOR: ByteBuffer(hex: "bb" + count))
            #expect(throws: CBORError.self) { try result.decodeUTxOs() }
        }
    }
}
