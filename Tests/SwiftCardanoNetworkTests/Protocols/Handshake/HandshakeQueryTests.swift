import Testing
import NIOCore
import NIOPosix
@testable import SwiftCardanoNetwork

private let alloc = ByteBufferAllocator()

private func bytes(_ buf: ByteBuffer) -> [UInt8] {
    buf.getBytes(at: buf.readerIndex, length: buf.readableBytes) ?? []
}

private func ntn(magic: UInt32 = 764_824_073, query: Bool = false) -> HandshakeVersionData {
    .nodeToNode(networkMagic: magic, initiatorOnly: false, peerSharing: 0, query: query)
}

// MARK: - Codec

@Suite("Handshake query codec") struct HandshakeQueryCodecTests {
    private let codec = HandshakeQueryCodec(mode: .nodeToNode)

    @Test("query reply round-trips, highest version first, with v16 Peras")
    func queryReplyRoundTrip() throws {
        let table = [
            QueriedVersion(version: 14, versionData: ntn()),
            QueriedVersion(version: 16, versionData: ntn(), perasSupport: true),
            QueriedVersion(version: 15, versionData: ntn()),
        ]
        var buf = try codec.encode(.queryReply(table), allocator: alloc)
        guard case .queryReply(let decoded) = try codec.decode(&buf) else {
            Issue.record("Expected .queryReply"); return
        }
        #expect(decoded.map(\.version) == [16, 15, 14])
        #expect(decoded[0].perasSupport == true)
        #expect(decoded[1].perasSupport == nil)
        #expect(decoded[2].perasSupport == nil)
        #expect(buf.readableBytes == 0)
    }

    @Test("v16 version data has five fields; v15 has four")
    func v16HasPerasField() throws {
        var buf = try codec.encode(.queryReply([
            QueriedVersion(version: 15, versionData: ntn()),
            QueriedVersion(version: 16, versionData: ntn(), perasSupport: false),
        ]), allocator: alloc)
        // [3, {15: [magic, false, 0, false], 16: [magic, false, 0, false, false]}]
        let b = bytes(buf)
        #expect(b.contains(0x84))  // 4-element array for v15
        #expect(b.contains(0x85))  // 5-element array for v16
        _ = try codec.decode(&buf)
    }

    @Test("unknown trailing version-data fields are skipped, not misread")
    func skipsUnknownFields() throws {
        // [3, {16: [2, false, 0, false, true, [1, "x"], h'00'], 17: [2, true, 1, false, false]}]
        let raw: [UInt8] = [
            0x82, 0x03, 0xA2,
            0x10, 0x87, 0x02, 0xF4, 0x00, 0xF4, 0xF5, 0x82, 0x01, 0x61, 0x78, 0x41, 0x00,
            0x11, 0x85, 0x02, 0xF5, 0x01, 0xF4, 0xF4,
        ]
        var buf = alloc.buffer(bytes: raw)
        guard case .queryReply(let table) = try codec.decode(&buf) else {
            Issue.record("Expected .queryReply"); return
        }
        #expect(table.map(\.version) == [17, 16])
        #expect(table[1].perasSupport == true)
        guard case .nodeToNode(let magic, let initiatorOnly, let ps, _) = table[0].versionData else {
            Issue.record("Expected NtN data"); return
        }
        #expect(magic == 2)
        #expect(initiatorOnly == true)
        #expect(ps == 1)
    }

    @Test("the normal codec still rejects a query reply")
    func normalCodecRejectsQueryReply() throws {
        var buf = try codec.encode(.queryReply([QueriedVersion(version: 15, versionData: ntn())]), allocator: alloc)
        #expect(throws: HandshakeError.self) {
            _ = try HandshakeCodec(mode: .nodeToNode).decode(&buf)
        }
    }
}

// MARK: - Version data encoding fixes

@Suite("Handshake version data encoding") struct HandshakeVersionDataEncodingTests {

    @Test("NtC before v15 sends a bare network magic")
    func ntcLegacyBareMagic() throws {
        let codec = HandshakeCodec(mode: .nodeToClient)
        let buf = try codec.encode(.acceptVersion(NodeToClientVersion.v14, .nodeToClient(networkMagic: 2)), allocator: alloc)
        // [1, 32782, 2]
        #expect(bytes(buf) == [0x83, 0x01, 0x19, 0x80, 0x0E, 0x02])
    }

    @Test("NtC v15+ sends [magic, query]")
    func ntcModernArray() throws {
        let codec = HandshakeCodec(mode: .nodeToClient)
        let buf = try codec.encode(.acceptVersion(NodeToClientVersion.v15, .nodeToClient(networkMagic: 2, query: true)), allocator: alloc)
        // [1, 32783, [2, true]]
        #expect(bytes(buf) == [0x83, 0x01, 0x19, 0x80, 0x0F, 0x82, 0x02, 0xF5])
    }

    @Test("query without peerSharing still writes four fields")
    func positionalFieldsFilled() throws {
        let codec = HandshakeCodec(mode: .nodeToNode)
        let vd = HandshakeVersionData.nodeToNode(networkMagic: 1, initiatorOnly: true, peerSharing: nil, query: true)
        var buf = try codec.encode(.acceptVersion(14, vd), allocator: alloc)
        #expect(bytes(buf) == [0x83, 0x01, 0x0E, 0x84, 0x01, 0xF5, 0x00, 0xF5])
        _ = try codec.decode(&buf)
    }

    @Test("refuse text longer than 65,535 bytes round-trips")
    func longRefuseText() throws {
        let codec = HandshakeCodec(mode: .nodeToNode)
        let text = String(repeating: "x", count: 70_000)
        var buf = try codec.encode(.refuse(.refused(15, text)), allocator: alloc)
        guard case .refuse(.refused(let v, let decoded)) = try codec.decode(&buf) else {
            Issue.record("Expected .refuse(.refused)"); return
        }
        #expect(v == 15)
        #expect(decoded.count == 70_000)
    }
}

// MARK: - Defaults

@Suite("NtN version defaults") struct NtNVersionDefaultsTests {

    @Test("v15 and v14 are proposed by default")
    func defaultVersions() {
        #expect(NodeToNodeVersion.supported == [15, 14])
        #expect(ProtocolConfig().ntnVersions == [15, 14])
        #expect(ProtocolConfig().initiatorOnly == true)
    }

    @Test("logging defaults to stderr")
    func loggingDefault() {
        #expect(LoggingConfig().destination == "stderr")
    }

    @Test("Point exposes slot and hash hex")
    func pointHex() {
        let point = Point.blockPoint(slot: 42, hash: [0x00, 0xAB, 0xFF])
        #expect(point.slot == 42)
        #expect(point.hashHex == "00abff")
        #expect(Point.origin.hashHex == nil)
        #expect(Point.origin.slot == nil)
    }
}

// MARK: - Against the mock node

@Suite("Handshake query and v15 against the mock node", .serialized)
struct HandshakeQueryMockTests {

    private func config(port: Int) -> CardanoNetworkConfiguration {
        var config = CardanoNetworkConfiguration()
        config.connection.host = "127.0.0.1"
        config.connection.port = port
        return config
    }

    @Test("negotiates v15 by default")
    func negotiatesV15() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        let node = try await MockCardanoNode(config: MockNodeConfig(), group: group)

        let conn = try await CardanoNode.connectToNode(config: config(port: node.port), group: group)
        #expect(conn.negotiatedVersion?.version == NodeToNodeVersion.v15)

        await conn.close()
        try? await node.stop()
    }

    @Test("queryNodeVersions returns the node's table, including v16")
    func queryNodeVersions() async throws {
        var mock = MockNodeConfig()
        mock.queryReplyIncludesV16 = true
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        let node = try await MockCardanoNode(config: mock, group: group)

        let versions = try await CardanoNode.queryNodeVersions(config: config(port: node.port), group: group)
        #expect(versions.map(\.version) == [16, 15, 14])
        #expect(versions.first?.perasSupport == true)

        try? await node.stop()
    }

    @Test("initiatorOnly proposes InitiatorOnly with peer sharing off")
    func initiatorOnlyProposal() {
        var proto = ProtocolConfig()
        proto.initiatorOnly = true
        proto.peerSharing = 1
        let map = HandshakeClient.versionMap(config: proto, mode: .nodeToNode, networkMagic: 1)
        #expect(map.keys.sorted() == [14, 15])
        for vd in map.values {
            guard case .nodeToNode(_, let io, let ps, let query) = vd else {
                Issue.record("Expected NtN version data"); return
            }
            #expect(io == true)
            #expect(ps == 0)
            #expect(query == false)
        }
    }

    @Test("a two-way proposal keeps peer sharing and sets query only when asked")
    func twoWayProposal() {
        var proto = ProtocolConfig()
        proto.initiatorOnly = false
        proto.peerSharing = 1
        let normal = HandshakeClient.versionMap(config: proto, mode: .nodeToNode, networkMagic: 1)
        let query = HandshakeClient.versionMap(config: proto, mode: .nodeToNode, networkMagic: 1, query: true)
        guard case .nodeToNode(_, let io, let ps, let q) = normal[15],
              case .nodeToNode(_, _, _, let q2) = query[15] else {
            Issue.record("Expected NtN version data"); return
        }
        #expect(io == false)
        #expect(ps == 1)
        #expect(q == false)
        #expect(q2 == true)
    }
}
