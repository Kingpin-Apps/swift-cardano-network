import Testing
import NIOCore
import NIOPosix
@testable import SwiftCardanoNetwork

@Suite("NodeToNodeConnection keepAlive", .serialized)
struct KeepAliveClientTests {

    private func config(port: Int, interval: Double, timeout: Double = 1) -> CardanoNetworkConfiguration {
        var config = CardanoNetworkConfiguration()
        config.connection.host = "127.0.0.1"
        config.connection.port = port
        config.protocol.keepAliveIntervalSeconds = interval
        config.protocol.keepAliveTimeoutSeconds = timeout
        return config
    }

    @Test("keepAlive() returns a round-trip time, repeatedly")
    func oneShotProbes() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        let node = try await MockCardanoNode(config: MockNodeConfig(), group: group)

        let conn = try await CardanoNode.connectToNode(config: config(port: node.port, interval: 0), group: group)
        for _ in 0..<3 {
            let rtt = try await conn.keepAlive()
            #expect(rtt > .zero)
            #expect(rtt < .seconds(1))
        }

        await conn.close()
        try? await node.stop()
    }

    @Test("a connection assembled from TCPTransport and HandshakeClient works")
    func assembledFromParts() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        let node = try await MockCardanoNode(config: MockNodeConfig(), group: group)

        let cfg = config(port: node.port, interval: 0)
        let (channel, demux) = try await TCPTransport(
            config: cfg.connection, protocolConfig: cfg.protocol, group: group
        ).connect()
        let negotiated = try await HandshakeClient(
            channel: channel, demux: demux, config: cfg.protocol, mode: .nodeToNode
        ).negotiate(networkMagic: cfg.connection.networkMagic)
        let conn = NodeToNodeConnection(
            channel: channel, demux: demux, protocolConfig: cfg.protocol, negotiatedVersion: negotiated
        )
        #expect(conn.negotiatedVersion?.version == NodeToNodeVersion.v15)
        let rtt = try await conn.keepAlive()
        #expect(rtt > .zero)

        await conn.close()
        try? await node.stop()
    }

    @Test("concurrent probes share the protocol without an agency violation")
    func concurrentProbes() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        let node = try await MockCardanoNode(config: MockNodeConfig(), group: group)

        let conn = try await CardanoNode.connectToNode(config: config(port: node.port, interval: 0.05), group: group)
        try await withThrowingTaskGroup(of: Duration.self) { tasks in
            for _ in 0..<5 { tasks.addTask { try await conn.keepAlive() } }
            for try await rtt in tasks { #expect(rtt > .zero) }
        }

        await conn.close()
        try? await node.stop()
    }

    @Test("keepAlive() times out when the peer does not answer")
    func oneShotTimeout() async throws {
        var mock = MockNodeConfig()
        mock.keepAliveResponds = false
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        let node = try await MockCardanoNode(config: mock, group: group)

        let conn = try await CardanoNode.connectToNode(config: config(port: node.port, interval: 0), group: group)
        await #expect(throws: KeepAliveError.self) {
            _ = try await conn.keepAlive(timeoutSeconds: 0.2)
        }

        await conn.close()
        try? await node.stop()
    }

    @Test("a failed background probe closes the connection")
    func backgroundFailureCloses() async throws {
        var mock = MockNodeConfig()
        mock.keepAliveResponds = false
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        let node = try await MockCardanoNode(config: mock, group: group)

        let conn = try await CardanoNode.connectToNode(
            config: config(port: node.port, interval: 0.05, timeout: 0.2), group: group
        )
        #expect(conn.channel.isActive)
        // interval + timeout + slack
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(!conn.channel.isActive)

        await conn.close()
        try? await node.stop()
    }

    @Test("keepAlive() on a connection without KeepAlive throws")
    func unavailable() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { shutdownEventLoopGroup(group) }
        var mock = MockNodeConfig()
        mock.requireHandshake = false
        let node = try await MockCardanoNode(config: mock, group: group)

        var cfg = config(port: node.port, interval: 0)
        cfg.connection.host = "127.0.0.1"
        let conn = try await CardanoNode.connectToNodeWithoutHandshake(config: cfg, group: group)
        await #expect(throws: KeepAliveUnavailableError.self) {
            _ = try await conn.keepAlive()
        }

        await conn.close()
        try? await node.stop()
    }
}
