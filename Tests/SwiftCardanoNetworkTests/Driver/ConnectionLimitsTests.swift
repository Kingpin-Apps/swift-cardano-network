import Foundation
import Logging
import NIOCore
import NIOPosix
import Testing

@testable import SwiftCardanoNetwork

private typealias ID = MuxSDU.ProtocolID

private func point(_ slot: UInt64, _ byte: UInt8 = 0xAA) -> Point {
    .blockPoint(slot: slot, hash: Array(repeating: byte, count: 32))
}

/// `[4, 24(bytes)]` with a body of `count` zero bytes.
private func blockMessage(bytes count: Int) throws -> [UInt8] {
    let body = ByteBuffer(repeating: 0, count: count)
    let message = try BlockFetchCodec().encode(.block(body), allocator: ByteBufferAllocator())
    return Array(message.readableBytesView)
}

private let startBatch: [UInt8] = [0x81, 0x02]
private let batchDone: [UInt8] = [0x81, 0x05]

// MARK: - Message size

@Suite("Limits on what a peer may send") struct PeerSizeLimitTests {

    @Test("a block that never ends is refused at the size limit")
    func unfinishedBlock() async throws {
        try await ManualPeer.withPeer { connection, peer in
            peer.answer { _ in [startBatch] }
            let blockFetch = connection.blockFetch
            let fetch = Task {
                try await failure { try await blockFetch.fetch(from: point(1), to: point(9)) as [ByteBuffer] }
            }
            try await peer.waitFor(1, ID.blockFetch)
            // Declares 2^44 bytes.
            let head = hexBytes("82 04 d8 18 5b 00 00 10 00 00 00 00 00")
            let zeros = [UInt8](repeating: 0, count: 500_000)
            for part in [head] + Array(repeating: zeros, count: 6) {
                try? await peer.send(part, ID.blockFetch)
            }
            guard case ProtocolError.messageTooLarge(_, _, let limit)? = try await fetch.value else {
                Issue.record("expected messageTooLarge, got \(String(describing: try await fetch.value))")
                return
            }
            #expect(limit == 2_500_000)
            try await peer.waitForDisconnect()
        }
    }

    @Test("a complete message above the limit is refused, one below it is read", arguments: [true, false])
    func completeBlock(tooLarge: Bool) async throws {
        let block = try blockMessage(bytes: tooLarge ? 2_600_000 : 2_400_000)
        try await ManualPeer.withPeer { connection, peer in
            peer.answer { _ in [startBatch, block, batchDone] }
            let blockFetch = connection.blockFetch
            let error = try await failure {
                let blocks: [ByteBuffer] = try await blockFetch.fetch(from: point(1), to: point(1))
                #expect(blocks.map(\.readableBytes) == [2_400_000])
            }
            if tooLarge {
                guard case ProtocolError.messageTooLarge? = error else {
                    Issue.record("got \(String(describing: error))")
                    return
                }
            } else {
                #expect(error == nil)
            }
        }
    }

    @Test("limits do not apply to a local node by default")
    func localNodeHasNoLimit() {
        let limits = ProtocolLimits.limits(protocolID: ID.localStateQuery, config: ProtocolConfig())
        #expect(limits.maxMessageBytes(LocalStateQueryState.querying) == nil)
        #expect(limits.receiveSeconds(LocalStateQueryState.querying) == nil)
        #expect(ProtocolConfig().inboundQueueLimits.maxBytes(protocolID: ID.localStateQuery) == nil)
    }

    @Test("an unfinished message is scanned once, however many segments it takes")
    func incrementalScan() throws {
        // An open list of integers in one-byte pieces: quadratic work would need
        // more than 10^10 steps.
        var reassembler = MessageReassembler(codec: PeerSharingCodec())
        reassembler.append(ByteBuffer(bytes: [0x82, 0x01, 0x9f]))
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<150_000 {
            reassembler.append(ByteBuffer(bytes: [0x00]))
            #expect(try reassembler.next() == nil)
        }
        #expect(clock.now - start < .seconds(5))
    }

    @Test("messages come out whole from any segmentation")
    func reassembly() throws {
        let block = try blockMessage(bytes: 100)
        let wire = startBatch + block + block + batchDone
        for size in [1, 2, 7, 64, wire.count] {
            var reassembler = MessageReassembler(codec: BlockFetchCodec())
            var kinds: [String] = []
            var rest = wire[...]
            while !rest.isEmpty {
                reassembler.append(ByteBuffer(bytes: rest.prefix(size)))
                rest = rest.dropFirst(size)
                while let message = try reassembler.next() {
                    switch message {
                    case .startBatch: kinds.append("start")
                    case .block(let body): kinds.append("block\(body.readableBytes)")
                    case .batchDone: kinds.append("done")
                    default: kinds.append("other")
                    }
                }
            }
            #expect(kinds == ["start", "block100", "block100", "done"], "segments of \(size)")
            #expect(!reassembler.hasUnreadBytes)
        }
    }
}

// MARK: - Inbound queues

@Suite("Inbound queues") struct InboundQueueLimitTests {

    @Test("a flood on a protocol that is not being read closes the connection")
    func floodClosesConnection() async throws {
        try await ManualPeer.withPeer({ $0.protocol.inboundQueueLimits.standardBytes = 10_000 }) {
            connection, peer in
            // Registered, and nobody reads it.
            let stream = connection.demux.register(protocolID: ID.txSubmission2)
            for _ in 0..<20 { try? await peer.send([UInt8](repeating: 0, count: 1_000), ID.txSubmission2) }
            try await peer.waitForDisconnect()
            var bytes = 0
            for await sdu in stream { bytes += sdu.payload.readableBytes }
            #expect(bytes <= 10_000)
        }
    }

    @Test("empty and tiny segments count as well")
    func overheadCounts() {
        let queue = InboundQueue(maxBytes: 1_000)
        let sdu = MuxSDU(timestamp: 0, protocolID: 4, payload: ByteBuffer(bytes: [0]))
        var accepted = 0
        while queue.push(sdu), accepted < 1_000 { accepted += 1 }
        #expect(accepted == 1_000 / (1 + InboundQueue.segmentOverhead))
    }

    @Test("reading makes room again")
    func readingReleases() async {
        let queue = InboundQueue(maxBytes: 200)
        let sdu = MuxSDU(timestamp: 0, protocolID: 4, payload: ByteBuffer(repeating: 1, count: 100))
        var reader = queue.stream.makeAsyncIterator()
        for _ in 0..<50 {
            #expect(queue.push(sdu))
            #expect(await reader.next()?.payload.readableBytes == 100)
        }
    }
}

// MARK: - Back-pressure

@Suite("Reading pauses while a download is not taken") struct BackPressureTests {

    private let sdu = MuxSDU(
        timestamp: 0, protocolID: ID.blockFetch | 0x8000, payload: ByteBuffer(repeating: 1, count: 936))

    @Test("data that was asked for pauses reading, and other data counts as a flood")
    func gate() async {
        let gate = ReadGate()
        let queue = InboundQueue(maxBytes: 10_000, gate: gate)
        var reader = queue.stream.makeAsyncIterator()
        queue.setExpecting(true)
        for _ in 0..<4 { #expect(queue.push(sdu)) }
        #expect(!gate.isClosed)
        #expect(queue.push(sdu))
        #expect(gate.isClosed)
        // What was on its way is accepted, also above the limit.
        for _ in 0..<10 { #expect(queue.push(sdu)) }
        for _ in 0..<12 { _ = await reader.next() }
        #expect(gate.isClosed)
        _ = await reader.next()
        #expect(!gate.isClosed)
        #expect(gate.resumedAt != nil)

        for _ in 0..<10 { #expect(queue.push(sdu)) }
        #expect(gate.isClosed)
        queue.setExpecting(false)
        #expect(!gate.isClosed)
        #expect(!queue.push(sdu))
    }

    /// Run `body` while the reader of a download of 400 blocks of 100 kB waits for
    /// `start`. The task returns the number of bytes received.
    private func withLateReader(
        maxPause: Double = 60,
        _ body: (NodeToNodeConnection, ManualPeer, _ start: OneShot<Void>, Task<Int, any Error>) async throws -> Void
    ) async throws {
        let block = try blockMessage(bytes: 100_000)
        try await ManualPeer.withPeer({
            $0.protocol.inboundQueueLimits.blockFetchBytes = 1_000_000
            $0.protocol.replyTimeLimits.blockFetchSeconds = maxPause
        }) { connection, peer in
            peer.answer { message in
                message.protocolID == ID.blockFetch
                    ? [startBatch] + Array(repeating: block, count: 400) + [batchDone]
                    : [[0x82, 0x01] + message.payload[2...]]
            }
            let session = connection.demux.session(
                protocolID: ID.blockFetch, channel: connection.channel, codec: BlockFetchCodec(),
                idle: BlockFetchState.idle, protocolName: "blockFetch", logger: Logger(label: "test"))
            let start = OneShot<Void>()
            let download = Task {
                try await session.exchange { driver, _ in
                    try await driver.send(.requestRange(from: .origin, to: point(9))) { _ in BlockFetchState.busy }
                    try await start.value()
                    var bytes = 0
                    while true {
                        let message = try await driver.receive { message, state in
                            try (state as? BlockFetchState)?.afterReceive(message) ?? state
                        }
                        if case .block(let body) = message { bytes += body.readableBytes }
                        if case .batchDone = message { return bytes }
                    }
                }
            }
            defer { start.settle(.success(())) }
            try await eventually { connection.demux.isReadingPaused }
            try await body(connection, peer, start, download)
        }
    }

    @Test("a large download survives a reader that is late, and so does a probe")
    func lateReader() async throws {
        try await withLateReader { connection, _, start, download in
            async let probe = failure { try await connection.keepAlive(timeoutSeconds: 0.1) }
            try await Task.sleep(for: .milliseconds(400))
            #expect(connection.channel.isActive)
            #expect(connection.demux.isReadingPaused)
            start.settle(.success(()))
            #expect(try await download.value == 40_000_000)
            _ = try await probe
            #expect(!connection.demux.isReadingPaused)
            #expect(connection.channel.isActive)
        }
    }

    @Test("a probe does not time out while reading is paused")
    func probeWhilePaused() async throws {
        try await withLateReader { connection, _, start, _ in
            let gaveUp = Locked(false)
            let probe = Task {
                defer { gaveUp.withLock { $0 = true } }
                return try await connection.keepAlive(timeoutSeconds: 0.05)
            }
            try await Task.sleep(for: .milliseconds(400))
            #expect(!gaveUp.withLock { $0 })
            probe.cancel()
            _ = try? await probe.value
        }
    }

    @Test("a pause cannot hide the end of the connection for ever")
    func closeWhilePaused() async throws {
        // The peer's close comes after the data that is not read.
        try await withLateReader(maxPause: 0.4) { connection, peer, _, _ in
            await peer.stop()
            try await eventually { !connection.channel.isActive }
        }
    }
}

// MARK: - Time limits

@Suite("Time limits and delays on this side") struct TimeLimitTests {

    @Test("a limit is extended for unread data, but not without end")
    func unreadData() {
        var limit = TimeLimit(seconds: 5)
        let unread = InboundStatus(hasUnreadData: { true })
        for _ in 0..<TimeLimit.maxExtensions { #expect(limit.secondsLeft(unread) == 5) }
        #expect(limit.secondsLeft(unread) == nil)
        var other = TimeLimit(seconds: 5)
        #expect(other.secondsLeft(InboundStatus()) == nil)
    }

    @Test("a limit starts again after a pause in reading")
    func pause() {
        var limit = TimeLimit(seconds: 5)
        for _ in 0..<10 { #expect(limit.secondsLeft(InboundStatus(isReadingPaused: { true })) == 5) }
        let resumed = ContinuousClock.now
        let status = InboundStatus(readingResumedAt: { resumed })
        let left = limit.secondsLeft(status)
        #expect(left ?? 0 > 4)
        #expect(limit.secondsLeft(status) == nil)
    }

    @Test("a reply that arrived in time is not a timeout when its reader runs late")
    func lateReader() async throws {
        let (channel, demux) = try await makeChannel(Logger(label: "test"))
        let (stream, status) = demux.registerWithStatus(protocolID: ID.blockFetch)
        var reader = stream.makeAsyncIterator()
        let watch = ChannelWatch(channel: channel, seconds: 10, status: status)
        try await channel.writeInbound(MuxSDU(
            timestamp: 0, protocolID: ID.blockFetch | 0x8000, payload: ByteBuffer(bytes: startBatch)))
        await channel.testingEventLoop.advanceTime(by: .seconds(11))
        #expect(!watch.hasExpired)
        #expect(await reader.next() != nil)
        // The reader has the segment, and has not finished with it.
        await channel.testingEventLoop.advanceTime(by: .seconds(10))
        #expect(!watch.hasExpired)
        // It comes back for more, and the peer sends nothing.
        async let next = reader.next()
        try await eventually { !status.hasUnreadData() }
        await channel.testingEventLoop.advanceTime(by: .seconds(10))
        #expect(watch.hasExpired)
        #expect(await next == nil)
        #expect(!channel.isActive)
    }
}

@Suite("Time limits for a silent peer") struct SilentPeerTests {

    private func expectTimeout(_ error: (any Error)?, _ location: SourceLocation = #_sourceLocation) {
        guard case ProtocolError.timeout? = error else {
            Issue.record("expected a timeout, got \(String(describing: error))", sourceLocation: location)
            return
        }
    }

    @Test("the handshake ends and closes the socket")
    func handshake() async throws {
        let peer = try await ManualPeer(handshake: nil)
        var config = peer.configuration
        config.protocol.replyTimeLimits.handshakeSeconds = 0.1
        expectTimeout(try await failure { [config] in try await CardanoNode.connectToNode(config: config) })
        try await peer.waitForDisconnect()
        await peer.stop()
    }

    @Test("block fetch, peer sharing and chain sync requests end")
    func requests() async throws {
        let change: (inout CardanoNetworkConfiguration) -> Void = {
            $0.protocol.replyTimeLimits.blockFetchSeconds = 0.1
            $0.protocol.replyTimeLimits.chainSyncIntersectSeconds = 0.1
            $0.protocol.replyTimeLimits.chainSyncNextSeconds = 0.1
            $0.protocol.replyTimeLimits.chainSyncTipSeconds = 0.1
            $0.protocol.replyTimeLimits.peerSharingSeconds = 0.1
        }
        try await ManualPeer.withPeer(change) { connection, peer in
            let client = connection.blockFetch
            expectTimeout(try await failure {
                try await client.fetch(from: point(1), to: point(2)) as [ByteBuffer]
            })
            try await peer.waitForDisconnect()
        }
        try await ManualPeer.withPeer(change) { connection, _ in
            let client = PeerSharingClient(channel: connection.channel, demux: connection.demux)
            expectTimeout(try await failure { try await client.request(amount: 3) })
        }
        for points in [[], [point(5)]] {
            try await ManualPeer.withPeer(change) { connection, _ in
                let client = connection.chainSync
                expectTimeout(try await failure {
                    for try await _ in client.follow(from: points) as AsyncThrowingStream<ChainEvent, Error> {}
                })
            }
        }
        // The peer says that it is at the tip, and then nothing more.
        try await ManualPeer.withPeer(change) { connection, peer in
            peer.answer { _ in [[0x81, 0x01]] }
            let client = connection.chainSync
            expectTimeout(try await failure {
                for try await _ in client.follow() as AsyncThrowingStream<ChainEvent, Error> {}
            })
        }
    }

    @Test("the default limits are those of the reference")
    func defaults() {
        let config = ProtocolConfig()
        let chainSync = ProtocolLimits.limits(protocolID: ID.chainSync, config: config)
        #expect(chainSync.receiveSeconds(ChainSyncState.intersect) == 10)
        #expect(chainSync.receiveSeconds(ChainSyncState.canAwait) == 10)
        #expect(chainSync.receiveSeconds(ChainSyncState.mustReply) == 911)
        let blockFetch = ProtocolLimits.limits(protocolID: ID.blockFetch, config: config)
        #expect(blockFetch.receiveSeconds(BlockFetchState.streaming) == 60)
        #expect(ProtocolLimits.localHandshake(config: config).receiveSeconds(BlockFetchState.idle) == nil)
    }

    @Test("a peer that stops reading cannot hold up a probe or close()", arguments: [true, false])
    func peerStopsReading(probesFirst: Bool) async throws {
        let peer = try await ManualPeer(reads: false)
        let connection = try await CardanoNode.connectToNode(config: peer.configuration)
        // Fill the socket buffers.
        let filler = ByteBuffer(repeating: 0, count: 8_000_000)
        connection.channel.writeMessage(filler, protocolID: ID.blockFetch).whenComplete { _ in }

        if probesFirst {
            let error = try await failure { try await connection.keepAlive(timeoutSeconds: 0.1) }
            guard case KeepAliveError.timeout? = error else {
                Issue.record("got \(String(describing: error))")
                return
            }
        }
        #expect(try await failure(within: 4) { await connection.close() } == nil)
        #expect(!connection.channel.isActive)
        await peer.stop()
    }

    @Test("the background probe closes the connection of a peer that stops answering")
    func probeLoopCloses() async throws {
        try await ManualPeer.withPeer({
            $0.protocol.keepAliveIntervalSeconds = 0.05
            $0.protocol.keepAliveTimeoutSeconds = 0.05
        }) { connection, peer in
            let client = connection.chainSync
            #expect(try await failure {
                for try await _ in client.follow() as AsyncThrowingStream<ChainEvent, Error> {}
            } != nil)
            try await peer.waitForDisconnect()
        }
    }

    @Test("the first probe is sent right after the handshake")
    func firstProbe() async throws {
        try await ManualPeer.withPeer({ $0.protocol.keepAliveIntervalSeconds = 60 }) { _, peer in
            try await peer.waitFor(1, ID.keepAlive)
        }
    }

    @Test("a short probe of the app does not make the loop close a healthy connection")
    func shortProbeAndLoop() async throws {
        try await ManualPeer.withPeer({
            $0.protocol.keepAliveIntervalSeconds = 0.1
            $0.protocol.keepAliveTimeoutSeconds = 3
        }) { connection, peer in
            let respond: @Sendable (ManualPeer.Message) -> [[UInt8]] = { [[0x82, 0x01] + $0.payload[2...]] }
            // The loop's first probe is answered, and the app's is not yet.
            let first = try await peer.waitFor(1, ID.keepAlive)[0]
            async let short = failure { try await connection.keepAlive(timeoutSeconds: 0.05) }
            try await peer.send(respond(.init(protocolID: ID.keepAlive, payload: first))[0], ID.keepAlive)
            let second = try await peer.waitFor(2, ID.keepAlive)[1]
            #expect(try await short is KeepAliveError)
            // The loop has to probe while the response is owed.
            try await Task.sleep(for: .milliseconds(300))
            #expect(!peer.isDisconnected)
            #expect(peer.received(ID.keepAlive).count == 2)
            peer.answer(respond)
            try await peer.send(respond(.init(protocolID: ID.keepAlive, payload: second))[0], ID.keepAlive)
            try await peer.waitFor(4, ID.keepAlive)
            #expect(!peer.isDisconnected)
        }
    }

    @Test("a probe that waits behind the loop's first one keeps its own time limit")
    func probeBehindLoop() async throws {
        try await ManualPeer.withPeer({
            $0.protocol.keepAliveIntervalSeconds = 60
            $0.protocol.keepAliveTimeoutSeconds = 30
        }) { connection, peer in
            try await peer.waitFor(1, ID.keepAlive)
            let error = try await failure { try await connection.keepAlive(timeoutSeconds: 0.1) }
            #expect(error is KeepAliveError)
            #expect(!peer.isDisconnected)
        }
    }

    @Test("the loop does not cut short a longer probe of the app")
    func longProbeAndLoop() async throws {
        try await ManualPeer.withPeer({
            $0.protocol.keepAliveIntervalSeconds = 0.1
            $0.protocol.keepAliveTimeoutSeconds = 0.3
        }) { connection, peer in
            let respond: @Sendable (ManualPeer.Message) -> [[UInt8]] = { [[0x82, 0x01] + $0.payload[2...]] }
            let first = try await peer.waitFor(1, ID.keepAlive)[0]
            async let long = failure { try await connection.keepAlive(timeoutSeconds: 20) }
            try await Task.sleep(for: .milliseconds(20))
            try await peer.send(respond(.init(protocolID: ID.keepAlive, payload: first))[0], ID.keepAlive)
            let second = try await peer.waitFor(2, ID.keepAlive)[1]
            try await Task.sleep(for: .milliseconds(900))
            #expect(!peer.isDisconnected)
            peer.answer(respond)
            try await peer.send(respond(.init(protocolID: ID.keepAlive, payload: second))[0], ID.keepAlive)
            #expect(try await long == nil)
        }
    }

    @Test("a response that never comes ends the connection, also when the app's probe gave up")
    func owedForEver() async throws {
        try await ManualPeer.withPeer({
            $0.protocol.keepAliveIntervalSeconds = 0.1
            $0.protocol.keepAliveTimeoutSeconds = 0.3
        }) { connection, peer in
            let first = try await peer.waitFor(1, ID.keepAlive)[0]
            async let short = failure { try await connection.keepAlive(timeoutSeconds: 0.05) }
            try await peer.send([0x82, 0x01] + first[2...], ID.keepAlive)
            _ = try await short
            try await peer.waitForDisconnect()
        }
    }

    @Test("a peer that answers late is still in step after the probe that gave up")
    func lateProbeResponse() async throws {
        try await ManualPeer.withPeer { connection, peer in
            let first = try await failure { try await connection.keepAlive(timeoutSeconds: 0.05) }
            #expect(first is KeepAliveError)
            guard case ProtocolError.replyPending? = try await failure({
                try await connection.keepAlive(timeoutSeconds: 1)
            }) else {
                Issue.record("a probe was sent while a response is owed")
                return
            }
            let probe = try await peer.waitFor(1, ID.keepAlive)[0]
            try await peer.send([0x82, 0x01] + probe[2...], ID.keepAlive)
            peer.answer { [[0x82, 0x01] + $0.payload[2...]] }
            try await retryWhilePending { _ = try await connection.keepAlive(timeoutSeconds: 1) }
        }
    }

    @Test("a wrong cookie closes the connection")
    func wrongCookie() async throws {
        try await ManualPeer.withPeer { connection, peer in
            peer.answer { _ in [[0x82, 0x01, 0x19, 0xFF, 0xFF]] }
            guard case KeepAliveError.cookieMismatch? = try await failure({
                try await connection.keepAlive(timeoutSeconds: 1)
            }) else {
                Issue.record("expected cookieMismatch")
                return
            }
            try await peer.waitForDisconnect()
        }
    }
}

/// Repeat `work` until the owed reply has been read.
func retryWhilePending<Output>(_ work: () async throws -> Output) async throws -> Output {
    let deadline = ContinuousClock.now + .seconds(5)
    while true {
        do {
            return try await work()
        } catch ProtocolError.replyPending where ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

// MARK: - Framing, direction and unknown protocols

@Suite("Connection failures") struct ConnectionFailureTests {

    @Test("a framing error, a wrong direction or an unknown protocol ends the connection and its calls",
        arguments: [
            // A segment above the size limit, an empty one, one that the peer sends
            // as the initiator, and protocol 99.
            [0, 0, 0, 0, 0x80, 0x03, 0xFF, 0xFF],
            [0, 0, 0, 0, 0x80, 0x03, 0x00, 0x00],
            [0, 0, 0, 0, 0x00, 0x02, 0x00, 0x02, 0x81, 0x00],
            [0, 0, 0, 0, 0x80, 0x63, 0x00, 0x01, 0x00],
        ] as [[UInt8]])
    func connectionEnds(frame: [UInt8]) async throws {
        try await ManualPeer.withPeer { connection, peer in
            let client = connection.chainSync
            let follow = Task {
                try await failure {
                    for try await _ in client.follow() as AsyncThrowingStream<ChainEvent, Error> {}
                }
            }
            try await peer.waitFor(1, ID.chainSync)
            try await peer.write(frame)
            #expect(try await follow.value != nil)
            try await peer.waitForDisconnect()
        }
    }

    @Test("data for a known protocol that was not started does not end the connection")
    func knownProtocolIsDropped() async throws {
        try await ManualPeer.withPeer { connection, peer in
            try await peer.send([0x81, 0x00], ID.peerSharing)
            peer.answer { [[0x82, 0x01] + $0.payload[2...]] }
            _ = try await connection.keepAlive(timeoutSeconds: 2)
            #expect(!peer.isDisconnected)
        }
    }

    @Test("many bad frames give one log line")
    func oneLogLine() async throws {
        let lines = Locked(0)
        let logger = Logger(label: "test") { _ in CountingLogHandler(lines: lines) }
        let channel = try await makeChannel(logger)
        for _ in 0..<50 {
            let sdu = MuxSDU(timestamp: 0, protocolID: 99 | 0x8000, payload: ByteBuffer(bytes: [0]))
            _ = try? await channel.0.writeInbound(sdu)
        }
        #expect(lines.withLock { $0 } == 1)
        #expect(!channel.0.isActive)
    }

    @Test("dropped data of a protocol that was not started is logged once")
    func droppedDataLoggedOnce() async throws {
        let lines = Locked(0)
        let logger = Logger(label: "test") { _ in CountingLogHandler(lines: lines) }
        let (channel, _) = try await makeChannel(logger)
        for _ in 0..<50 {
            try await channel.writeInbound(
                MuxSDU(timestamp: 0, protocolID: 3 | 0x8000, payload: ByteBuffer(bytes: [0])))
        }
        #expect(lines.withLock { $0 } == 1)
        _ = try? await channel.finish()
    }

    @Test("a stream registered after the close, or replaced, ends")
    func streamsEnd() async throws {
        let (channel, demux) = try await makeChannel(Logger(label: "test"))
        let replaced = demux.register(protocolID: ID.chainSync)
        let current = demux.register(protocolID: ID.chainSync)
        #expect(try await failure { for await _ in replaced {} } == nil)
        try await channel.writeInbound(
            MuxSDU(timestamp: 0, protocolID: ID.chainSync | 0x8000, payload: ByteBuffer(bytes: [7])))
        _ = try? await channel.finish()
        var count = 0
        for await _ in current { count += 1 }
        #expect(count == 1)
        let late = demux.register(protocolID: ID.blockFetch)
        #expect(try await failure { for await _ in late {} } == nil)
    }
}

// MARK: - Connecting

@Suite("Failed connects") struct FailedConnectTests {

    @Test("a failed handshake closes the socket", arguments: [
        // Refused, a message that makes no sense, a version that was not proposed,
        // version 0, and another network.
        "82 02 82 00 81 0e", "81 09",
        "83 01 18 63 84 1a 2d964a09 f4 00 f4", "83 01 00 84 1a 2d964a09 f4 00 f4",
        "83 01 0e 84 01 f4 00 f4",
    ])
    func nodeToNode(answer: String) async throws {
        let peer = try await ManualPeer(handshake: hexBytes(answer))
        let config = peer.configuration
        #expect(try await failure { try await CardanoNode.connectToNode(config: config) } != nil)
        try await peer.waitForDisconnect()
        await peer.stop()
    }

    @Test("a local node with a wrong answer is refused as well")
    func nodeToClient() async throws {
        for answer in [
            ScriptedNode.acceptNodeToClient(0x8063), hexBytes("83 01 19 80 16 82 01 f4"),
        ] {
            let peer = try await ManualPeer(handshake: answer, local: true)
            let config = peer.configuration
            #expect(try await failure { try await CardanoNode.connectToClient(config: config) } != nil)
            try await peer.waitForDisconnect()
            await peer.stop()
        }
    }

    @Test("the errors name what was wrong")
    func errors() async throws {
        func error(_ answer: String, query: Bool = false) async throws -> (any Error)? {
            let peer = try await ManualPeer(handshake: hexBytes(answer))
            let config = peer.configuration
            let error = try await failure {
                if query {
                    _ = try await CardanoNode.queryNodeVersions(config: config)
                } else {
                    _ = try await CardanoNode.connectToNode(config: config)
                }
            }
            await peer.stop()
            return error
        }
        for query in [false, true] {
            guard case HandshakeError.versionNotProposed(99)? = try await error(
                "83 01 18 63 84 1a 2d964a09 f4 00 f4", query: query)
            else { Issue.record("version, query \(query)"); return }
            guard case HandshakeError.networkMagicMismatch(expected: 764_824_073, received: 1)? =
                try await error("83 01 0e 84 01 f4 00 f4", query: query)
            else { Issue.record("magic, query \(query)"); return }
        }
    }

    @Test("a configuration with repeated versions does not trap")
    func repeatedVersions() {
        var config = ProtocolConfig()
        config.ntnVersions = [15, 14, 15]
        let map = HandshakeClient.versionMap(config: config, mode: .nodeToNode, networkMagic: 1)
        #expect(map.keys.sorted() == [14, 15])
    }

    @Test("the connect timeout applies")
    func connectTimeout() async throws {
        // A listener with a full backlog does not accept, so the dial has to give up.
        let listener = socket(AF_INET, Int32(SOCK_STREAM), 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address -> Int in
                _ = bind(listener, address, length)
                _ = listen(listener, 1)
                _ = getsockname(listener, address, &length)
                return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    Int(UInt16(bigEndian: $0.pointee.sin_port))
                }
            }
        }
        var config = ConnectionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.connectTimeoutSeconds = 0.1
        var channels: [Channel] = []
        var timedOut = false
        for _ in 0..<300 where !timedOut {
            do {
                channels.append(try await TCPTransport(
                    config: config, protocolConfig: ProtocolConfig(),
                    group: MultiThreadedEventLoopGroup.singleton
                ).connect().0)
            } catch {
                timedOut = true
            }
        }
        #expect(timedOut)
        for channel in channels { try? await channel.close() }
    }

    @Test("a connect timeout that is not a number of seconds is refused",
        arguments: [0, -1, .nan, .infinity, 1e300])
    func invalidTimeout(seconds: Double) async throws {
        var config = ConnectionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.connectTimeoutSeconds = seconds
        let refused = try await failure { [config] in try await TCPTransport(
                    config: config, protocolConfig: ProtocolConfig(),
                    group: MultiThreadedEventLoopGroup.singleton
                ).connect() }
        guard case TransportError.invalidConnectTimeout? = refused else {
            Issue.record("got \(String(describing: refused))")
            return
        }
    }
}

// MARK: - Helpers

struct CountingLogHandler: LogHandler {
    let lines: Locked<Int>
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    init(lines: Locked<Int>) { self.lines = lines }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) { lines.withLock { $0 += 1 } }
}
