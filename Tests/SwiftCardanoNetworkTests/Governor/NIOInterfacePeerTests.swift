import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import SwiftCardanoNetwork

// MARK: - Raw peer

/// A TCP server that sends fixed bytes to each connection and records what it
/// receives. It knows nothing about the protocols.
private final class RawPeer: @unchecked Sendable {
    private let lock = NSLock()
    private var received = ByteBuffer()
    private var children: [Channel] = []
    private var server: Channel?

    init(group: EventLoopGroup, sends: [UInt8] = [], closes: Bool = false, reads: Bool = true)
        async throws
    {
        server = try await ServerBootstrap(group: group)
            .childChannelOption(ChannelOptions.autoRead, value: reads)
            .childChannelOption(ChannelOptions.socketOption(.so_rcvbuf), value: 4_096)
            .childChannelInitializer { channel in
                self.lock.withLock { self.children.append(channel) }
                return channel.pipeline.addHandler(Recorder(peer: self, sends: sends, closes: closes))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    var pid: PeerID {
        PeerID(host: "127.0.0.1", port: UInt16(server?.localAddress?.port ?? 0))
    }
    var accepted: Int { lock.withLock { children.count } }
    var bytes: [UInt8] { lock.withLock { Array(received.readableBytesView) } }

    var isOpen: Bool { lock.withLock { children.contains { $0.isActive } } }
    var isClosed: Bool {
        lock.withLock { !children.isEmpty && children.allSatisfy { !$0.isActive } }
    }

    func send(_ bytes: [UInt8]) {
        for channel in lock.withLock({ children }) {
            channel.writeAndFlush(ByteBuffer(bytes: bytes), promise: nil)
        }
    }

    func stop() async {
        for channel in lock.withLock({ children }) { try? await channel.close().get() }
        try? await server?.close().get()
    }

    private final class Recorder: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let peer: RawPeer, sends: [UInt8], closes: Bool

        init(peer: RawPeer, sends: [UInt8], closes: Bool) {
            (self.peer, self.sends, self.closes) = (peer, sends, closes)
        }

        func channelActive(context: ChannelHandlerContext) {
            if !sends.isEmpty {
                context.writeAndFlush(NIOAny(ByteBuffer(bytes: sends)), promise: nil)
            }
            if closes { context.close(promise: nil) }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            peer.lock.withLock { peer.received.writeImmutableBuffer(buffer) }
        }
    }
}

/// A listener that never accepts and whose queue is full, so that a further
/// dial gets no answer.
private final class SilentListener {
    private var descriptors: [Int32] = []
    let pid: PeerID

    init() throws {
        func makeSocket() -> Int32 {
            #if canImport(Darwin)
            socket(AF_INET, SOCK_STREAM, 0)
            #else
            socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)

        let listener = makeSocket()
        descriptors.append(listener)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                _ = bind(listener, generic, length)
                _ = listen(listener, 1)
                _ = getsockname(listener, generic, &length)
            }
        }
        pid = PeerID(host: "127.0.0.1", port: UInt16(bigEndian: address.sin_port))

        for _ in 0..<16 {
            let client = makeSocket()
            _ = fcntl(client, F_SETFL, O_NONBLOCK)
            descriptors.append(client)
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = connect(client, $0, length)
                }
            }
        }
    }

    deinit { for descriptor in descriptors { close(descriptor) } }
}

// MARK: - Helpers

private func segment(_ protocolField: UInt16, _ payload: [UInt8]) -> [UInt8] {
    [0, 0, 0, 0, UInt8(protocolField >> 8), UInt8(protocolField & 0xFF),
     UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)] + payload
}

private func label(_ event: InterfaceEvent) -> String {
    switch event {
    case .connected: "connected"
    case .initialized: "initialized"
    case .messageReceived(_, let m): "message \(m.protocolName)"
    case .errored(_, let e): e is PeerViolationError ? "violation" : "errored"
    case .disconnected: "disconnected"
    }
}

private func withInterface(
    limits: NIOInterfaceLimits = .init(),
    _ body: (NIOInterface, EventLoopGroup) async throws -> Void
) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer { shutdownEventLoopGroup(group) }
    let interface = NIOInterface(group: group, limits: limits)
    do {
        try await body(interface, group)
    } catch {
        await interface.close()
        throw error
    }
    await interface.close()
}

/// The events up to and including the first that satisfies `isLast`.
private func collect(
    _ interface: NIOInterface, until isLast: (InterfaceEvent) -> Bool
) async -> [InterfaceEvent] {
    var all: [InterfaceEvent] = []
    for await event in interface.events {
        all.append(event)
        if isLast(event) { break }
    }
    return all
}

private func isDisconnected(_ event: InterfaceEvent) -> Bool {
    if case .disconnected = event { true } else { false }
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return false
}

// MARK: - Tests

@Suite("NIOInterface — direction of messages", .serialized, .timeLimit(.minutes(1)))
struct NIOInterfaceDirectionTests {

    @Test(arguments: [
        // Replies to our own requests
        (segment(0x8008, [0x82, 0x01, 0x07]), ["message keepAlive"]),
        // A request of the peer, with the initiator's direction bit
        (segment(0x000A, [0x82, 0x00, 0x05]), ["message peerSharing"]),
        // Undecodable, and peer sharing in the wrong direction
        (segment(0x800A, [0xFF, 0xFF]), ["violation"]),
        (segment(0x800A, [0x82, 0x00, 0x05]), ["violation"]),
        (segment(0x000A, [0x82, 0x01, 0x80]), ["violation"]),
        // The peer starts KeepAlive or ChainSync itself
        (segment(0x0008, [0x82, 0x00, 0x07]), ["errored"]),
        (segment(0x0002, [0x82, 0x04, 0x81, 0x80]), ["errored"]),
    ])
    func directionBitIsPartOfTheDispatch(bytes: [UInt8], expected: [String]) async throws {
        try await withInterface { interface, group in
            let peer = try await RawPeer(group: group, sends: bytes, closes: true)
            await interface.dispatch(.connect(peer.pid))
            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["connected"] + expected + ["disconnected"])
            await peer.stop()
        }
    }

    @Test func splitMessageIsJoined() async throws {
        try await withInterface { interface, group in
            let bytes = segment(0x8008, [0x82]) + segment(0x8008, [0x01, 0x07])
            let peer = try await RawPeer(group: group, sends: bytes, closes: true)
            await interface.dispatch(.connect(peer.pid))
            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["connected", "message keepAlive", "disconnected"])
            await peer.stop()
        }
    }

    @Test(arguments: 1..<12)
    func splitHandshakeReplyIsJoined(at cut: Int) async throws {
        try await withInterface { interface, group in
            // MsgAcceptVersion(15, mainnet, peerSharing 0)
            let accept: [UInt8] = [
                0x83, 0x01, 0x0F, 0x84, 0x1A, 0x2D, 0x96, 0x4A, 0x09, 0xF4, 0x00, 0xF4,
            ]
            let bytes = segment(0x8000, Array(accept[..<cut])) + segment(0x8000, Array(accept[cut...]))
            let peer = try await RawPeer(group: group, sends: bytes, closes: true)
            await interface.dispatch(.connect(peer.pid))
            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["connected", "message handshake", "disconnected"])
            await peer.stop()
        }
    }

    @Test func messageThatNeverEndsIsCutOff() async throws {
        try await withInterface { interface, group in
            // An endless list of addresses in one-byte segments
            let bytes = segment(0x800A, [0x82, 0x01, 0x9F])
                + (0..<300).flatMap { _ in segment(0x800A, []) }
            let peer = try await RawPeer(group: group, sends: bytes)
            await interface.dispatch(.connect(peer.pid))
            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["connected", "violation", "disconnected"])
            await peer.stop()
        }
    }

    @Test func onlyShareRepliesAreSentAsResponder() async throws {
        try await withInterface { interface, group in
            let peer = try await RawPeer(group: group)
            await interface.dispatch(.connect(peer.pid))
            _ = await collect(interface) { if case .connected = $0 { true } else { false } }
            await interface.dispatch(.send(peer.pid, .keepAlive(.keepAlive(cookie: 7))))
            await interface.dispatch(.send(peer.pid, .peerSharing(.sharePeers([]))))
            #expect(await eventually { peer.bytes.count >= 21 })
            #expect(Array(peer.bytes.dropFirst(4).prefix(2)) == [0x00, 0x08])
            #expect(Array(peer.bytes.dropFirst(8 + 3 + 4).prefix(2)) == [0x80, 0x0A])
            await peer.stop()
        }
    }
}

@Suite("NIOInterface — slow and vanishing peers", .serialized, .timeLimit(.minutes(1)))
struct NIOInterfaceSlowPeerTests {

    @Test func closeRightAfterAcceptEndsWithOneDisconnected() async throws {
        try await withInterface { interface, group in
            let peer = try await RawPeer(group: group, closes: true)
            for _ in 0..<10 {
                await interface.dispatch(.connect(peer.pid))
                await interface.dispatch(.send(peer.pid, .keepAlive(.keepAlive(cookie: 1))))
                let events = await collect(interface, until: isDisconnected).map(label)
                #expect(events.last == "disconnected")
                #expect(events.filter { $0 == "disconnected" }.count == 1)
            }
            await peer.stop()
        }
    }

    @Test func peerThatStopsReadingIsClosedAndDelaysNobody() async throws {
        let limits = NIOInterfaceLimits(
            writeTimeout: .milliseconds(300), maxPendingWriteBytes: 64_000_000)
        try await withInterface(limits: limits) { interface, group in
            let stuck = try await RawPeer(group: group, reads: false)
            let good = try await RawPeer(group: group)
            await interface.dispatch(.connect(stuck.pid))
            await interface.dispatch(.connect(good.pid))
            var connected = 0
            _ = await collect(interface) {
                if case .connected = $0 { connected += 1 }
                return connected == 2
            }

            let big = AnyMiniProtocolMessage.peerSharing(.sharePeers(
                (0..<60_000).map { .ipv4(addr: 0xFFFF_0000 + $0, port: 60_000) }
            ))
            let clock = ContinuousClock()
            let elapsed = await clock.measure {
                for _ in 0..<10 { await interface.dispatch(.send(stuck.pid, big)) }
                await interface.dispatch(.send(good.pid, .keepAlive(.keepAlive(cookie: 7))))
            }
            // Only the encoding takes time. A blocked write would never end.
            #expect(elapsed < .seconds(20))
            #expect(await eventually { good.bytes.count >= 11 })

            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["errored", "disconnected"])
            guard case .disconnected(stuck.pid) = events.last else {
                Issue.record("the wrong peer was closed"); return
            }
            await stuck.stop()
            await good.stop()
        }
    }

    @Test func peerThatPassesTheByteLimitIsClosed() async throws {
        try await withInterface(limits: .init(maxPendingWriteBytes: 100)) { interface, group in
            let peer = try await RawPeer(group: group)
            await interface.dispatch(.connect(peer.pid))
            _ = await collect(interface) { if case .connected = $0 { true } else { false } }
            await interface.dispatch(.send(peer.pid, .peerSharing(.sharePeers(
                (0..<100).map { .ipv4(addr: $0, port: 1) }
            ))))
            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["errored", "disconnected"])
            await peer.stop()
        }
    }

    @Test func floodOfMessagesIsCutOffWhenNobodyReadsTheEvents() async throws {
        try await withInterface(limits: .init(maxPendingMessages: 100)) { interface, group in
            // 4000 MsgDone in one segment
            let flood = segment(0x000A, (0..<4_000).flatMap { _ in [0x81, 0x02] as [UInt8] })
            let peer = try await RawPeer(group: group, sends: flood + flood)
            await interface.dispatch(.connect(peer.pid))
            #expect(await eventually { peer.isClosed })
            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["connected"]
                + Array(repeating: "message peerSharing", count: 100) + ["errored", "disconnected"])
            await peer.stop()
        }
    }

    @Test func readingPausesUntilTheEventsAreTaken() async throws {
        // Far more than the limit. The messages are large, so that one read
        // from the socket holds only a few: the sender is held back instead of
        // being cut off.
        let count = 500
        let addresses = (0..<250).flatMap { _ in
            [0x83, 0x00, 0x1A, 0x0B, 0x00, 0x00, 0x01, 0x19, 0x0B, 0xB9] as [UInt8]
        }
        let message = segment(0x800A, [0x82, 0x01, 0x98, 250] + addresses)
        try await withInterface(limits: .init(maxPendingMessages: 160)) { interface, group in
            let peer = try await RawPeer(group: group)
            await interface.dispatch(.connect(peer.pid))
            _ = await collect(interface) { if case .connected = $0 { true } else { false } }
            #expect(await eventually { peer.isOpen })
            for _ in 0..<count {
                peer.send(message)
            }
            // Nobody takes an event for a while, which is long enough to pass
            // the limit if reading went on.
            try await Task.sleep(for: .milliseconds(600))
            var messages = 0
            let events = await collect(interface) {
                if case .messageReceived = $0 { messages += 1 }
                return messages == count || isDisconnected($0)
            }
            #expect(events.count == count)
            #expect(messages == count)
            await peer.stop()
        }
    }

    @Test func unansweredDialTimesOutWithoutBlockingDispatch() async throws {
        let listener = try SilentListener()
        try await withInterface(limits: .init(connectTimeout: .milliseconds(500))) { interface, _ in
            let clock = ContinuousClock()
            let elapsed = await clock.measure {
                await interface.dispatch(.connect(listener.pid))
            }
            #expect(elapsed < .milliseconds(400))
            let events = await collect(interface, until: isDisconnected)
            #expect(events.map(label) == ["errored", "disconnected"])
        }
        withExtendedLifetime(listener) {}
    }

    @Test func disconnectCancelsADialAndLetsTheNextOneStart() async throws {
        let listener = try SilentListener()
        try await withInterface(
            limits: .init(connectTimeout: .seconds(30), maxConcurrentDials: 1)
        ) { interface, group in
            let good = try await RawPeer(group: group)
            await interface.dispatch(.connect(listener.pid))
            await interface.dispatch(.connect(good.pid))      // waits for the first dial
            await interface.dispatch(.disconnect(listener.pid))
            let events = await collect(interface) { if case .connected = $0 { true } else { false } }
            #expect(events.map(label) == ["disconnected", "connected"])
            await good.stop()
        }
        withExtendedLifetime(listener) {}
    }
}

@Suite("OutboundGovernor + NIOInterface — misbehaving peers", .serialized, .timeLimit(.minutes(1)))
struct GovernorOverTCPTests {

    // MsgAcceptVersion(15, mainnet, peerSharing 0)
    private static let accept = segment(
        0x8000, [0x83, 0x01, 0x0F, 0x84, 0x1A, 0x2D, 0x96, 0x4A, 0x09, 0xF4, 0x00, 0xF4])

    @Test(arguments: [
        ([UInt8](), false),
        (segment(0x8008, [0x82, 0x01, 0x07]), true),   // reply that nobody asked for
        (segment(0x800A, [0xFF, 0xFF]), true),         // undecodable
    ])
    func violatorIsBannedAndClosedWithoutAnotherTick(extra: [UInt8], banned: Bool) async throws {
        try await withInterface { interface, group in
            let peer = try await RawPeer(group: group, sends: Self.accept + extra)
            let governor = OutboundGovernor(
                interface: interface, handshakeConfig: .init(networkMagic: 764_824_073))
            await governor.start()
            await governor.includePeer(peer.pid)
            await governor.housekeeping()

            events: for await event in governor.events {
                switch event {
                case .peerConnected where !banned: break events
                case .peerDisconnected: break events
                default: continue
                }
            }
            let state = await governor.peerSnapshot()[peer.pid]
            #expect(state?.isInitialized == !banned)
            #expect((state?.promotion == .banned) == banned)
            await governor.stop()
            await peer.stop()
        }
    }

    @Test(arguments: [[UInt8](), accept])
    func serverThatKeepsClosingIsDialledAgainAndNotBanned(sends: [UInt8]) async throws {
        try await withInterface { interface, group in
            let peer = try await RawPeer(group: group, sends: sends, closes: true)
            let governor = OutboundGovernor(
                interface: interface,
                handshakeConfig: .init(networkMagic: 764_824_073),
                promotionConfig: .init(retryDelay: .zero)
            )
            await governor.start()
            await governor.includePeer(peer.pid)
            for _ in 0..<2_000 where peer.accepted < 8 {
                await governor.housekeeping()
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(peer.accepted >= 8)
            #expect(await governor.promotionCounts().banned == 0)
            await governor.stop()
            await peer.stop()
        }
    }
}
