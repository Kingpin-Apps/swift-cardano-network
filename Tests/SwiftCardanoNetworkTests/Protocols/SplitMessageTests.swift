import NIOCore
import Testing

@testable import SwiftCardanoNetwork

/// The mux may cut a message at any byte. A codec has to say that such a message is
/// unfinished, because the driver takes every other error for a fault of the peer.
@Suite("Messages cut at any byte are unfinished, not malformed")
struct SplitMessageTests {

    private func expectUnfinished<Codec: ProtocolCodec>(
        _ codec: Codec, _ hex: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let bytes = hexBytes(hex)
        for length in 0..<bytes.count {
            var part = ByteBuffer(bytes: bytes.prefix(length))
            #expect(
                throws: CBORError.truncated, "\(hex) cut after \(length) bytes",
                sourceLocation: sourceLocation
            ) { try codec.decode(&part) }
        }
        var whole = ByteBuffer(bytes: bytes)
        #expect(throws: Never.self, "\(hex)", sourceLocation: sourceLocation) {
            _ = try codec.decode(&whole)
        }
        #expect(whole.readableBytes == 0, "\(hex)", sourceLocation: sourceLocation)
    }

    private static let handshakeAnswers = [
        "83 01 0e 84 1a2d964a09 f4 00 f4",  // accepted
        "83 01 10 85 1a2d964a09 f4 00 f4 f5",
        // Accepted, with later fields that are skipped.
        "83 01 10 89 1a2d964a09 f4 00 f4 f5 82 01 41 aa a1 01 02 c1 190100 63 616263",
        "82 02 82 00 83 0d 0e 191000",  // refused: no common version
        "82 02 83 01 0e 78 19 " + String(repeating: "61", count: 25),  // not understood
        "82 02 83 02 0e 63 616263",  // refused
    ]

    @Test("Handshake answers of a node-to-node peer", arguments: handshakeAnswers)
    func handshake(hex: String) {
        expectUnfinished(HandshakeCodec(mode: .nodeToNode), hex)
        expectUnfinished(HandshakeQueryCodec(mode: .nodeToNode), hex)
    }

    @Test("Handshake answers of a local node, proposals and version tables")
    func otherHandshakes() {
        for hex in ["83 01 198017 82 1a2d964a09 f4", "83 01 19800e 1a2d964a09"] {
            expectUnfinished(HandshakeCodec(mode: .nodeToClient), hex)
        }
        let table = "a2 0d 84 1a2d964a09 f4 00 f4 0e 84 1a2d964a09 f4 00 f4"
        expectUnfinished(HandshakeCodec(mode: .nodeToNode), "82 00" + table)
        expectUnfinished(HandshakeQueryCodec(mode: .nodeToNode), "82 03" + table)
    }

    @Test("A malformed handshake answer is still reported as malformed", arguments: [
        "81 01",  // too short a list
        "9f 01",  // a list of indefinite length
        "83 01 41 0e",  // the version is a byte string
        "83 01 0e 84 1a2d964a09 00",  // a number in place of a boolean
        "83 01 1a00010000",  // the version needs more than 16 bits
        "82 02 82 01 0e",  // a reason with a member missing
        "82 02 83 02 0e 41",  // bytes in place of a text
    ])
    func malformedHandshake(hex: String) {
        var bytes = ByteBuffer(hex: hex)
        do {
            _ = try HandshakeCodec(mode: .nodeToNode).decode(&bytes)
            Issue.record("\(hex) was read")
        } catch HandshakeError.malformedMessage {
        } catch { Issue.record("\(hex) gave \(error)") }
    }

    @Test("connectToNode reads an answer that arrives in two segments",
          arguments: ScriptedNode.acceptNodeToNode.indices.dropFirst())
    func splitAnswer(offset: Int) async throws {
        let answer = ScriptedNode.acceptNodeToNode
        try await ScriptedNode.withPeer(
            handshakeSegments: [Array(answer[..<offset]), Array(answer[offset...])],
            script: { _, _ in [] }
        ) { _, _ in }
    }

    @Test("Every other codec")
    func otherCodecs() {
        let point = "82 19 1000 42 aabb"
        for hex in [
            "81 00", "81 01", "83 02 82 06 d818 42 0102 82 " + point + " 05",
            "83 02 82 06 82 01 9f 02 ff 82 80 00", "83 02 d818 45 82 07 82 01 02 82 80 00",
            "83 03 80 82 80 00", "82 04 82 80" + point, "83 05" + point + "82 80 00",
            "82 06 82 80 00", "83 03 9f" + point.dropFirst(2) + "ff 82 80 00",
        ] { expectUnfinished(ChainSyncCodec(), hex) }
        for hex in ["83 00 80" + point, "81 02", "81 03", "82 04 d818 42 0102", "82 04 42 0102"] {
            expectUnfinished(BlockFetchCodec(), hex)
        }
        for hex in ["82 00 191000", "82 01 191000", "81 02"] {
            expectUnfinished(KeepAliveCodec(), hex)
        }
        for hex in [
            "82 00 05", "82 01 9f 83 00 1a04030201 190bb9 ff",
            "82 01 81 86 01 1a20010db8 00 00 01 190bb9",
        ] { expectUnfinished(PeerSharingCodec(), hex) }
        for hex in ["82 00 82 06 d818 42 0102", "81 01", "82 02 81 82 06 82 01 02"] {
            expectUnfinished(LocalTxSubmissionCodec(), hex)
        }
        for hex in [
            "82 02 05", "81 06", "82 06 82 06 d818 42 0102", "82 06 42 0102",
            "82 07 82 06 42 0102", "82 08 f5", "82 0a 83 191000 02 01",
            "83 0c 01 bf 61 61 82 01 20 ff",
        ] { expectUnfinished(LocalTxMonitorCodec(), hex) }
        for hex in ["82 00" + point, "81 01", "82 02 00", "82 04 81 82 01 9f 02 ff"] {
            expectUnfinished(LocalStateQueryCodec(), hex)
        }
    }
}
