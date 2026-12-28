import NIOCore
import Testing

@testable import SwiftCardanoNetwork

@Suite("Peer sharing addresses in the node's byte order")
struct PeerSharingWireTests {

    /// 1.2.3.4, 7.7.7.7 and 2001:db8::1, each with port 3001.
    private static let reply = """
        82 01 9f 83 00 1a04030201 190bb9 83 00 1a07070707 190bb9 \
        86 01 1a20010db8 00 00 01 190bb9 ff
        """
    private static let peers: [PeerAddress] = [
        .ipv4(addr: 0x0102_0304, port: 3001), .ipv4(addr: 0x0707_0707, port: 3001),
        .ipv6(addr: (0x2001_0DB8, 0, 0, 1), port: 3001),
    ]

    @Test("A shared address names the host that the peer meant")
    func reads() async throws {
        let reply = hexBytes(Self.reply)
        let peers = try await ScriptedNode.withPeer(
            handshake: hexBytes("83 01 0e 84 1a2d964a09 f4 01 f4"), script: { _, _ in [reply] }
        ) { peer, _ in try await peer.peerSharing().request(amount: 5) }
        #expect(peers == Self.peers)
        #expect(peers.map(\.host) == ["1.2.3.4", "7.7.7.7", "2001:db8:0:0:0:0:0:1"])
    }

    @Test("An address is written in the node's byte order")
    func writes() throws {
        let buffer = try PeerSharingCodec().encode(.sharePeers(Self.peers), allocator: .init())
        let definite = hexBytes(Self.reply.replacing("9f", with: "83").replacing(" ff", with: ""))
        #expect(Array(buffer.readableBytesView) == definite)
    }
}
