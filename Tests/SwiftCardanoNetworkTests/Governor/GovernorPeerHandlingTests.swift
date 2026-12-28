import Foundation
import Testing

@testable import SwiftCardanoNetwork

// MARK: - Harness

/// A clock that only moves when a test says so.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { time } }
    func advance(_ duration: Duration) { lock.withLock { time += duration } }
}

/// Forwards to an `EmulatedInterface`, but holds the `connect` command of one
/// peer (or, without a peer, the first `connect` command) until it is released.
/// Stands in for an interface that is slow.
private final class HeldInterface: Interface, @unchecked Sendable {
    let base = EmulatedInterface()
    private let lock = NSLock()
    private var _held: PeerID?
    var held: PeerID? { lock.withLock { _held } }
    private let gate: AsyncStream<Void>
    private let opener: AsyncStream<Void>.Continuation
    private let reached: AsyncStream<Void>
    private let reachedSignal: AsyncStream<Void>.Continuation

    var events: AsyncStream<InterfaceEvent> { base.events }

    init(holding held: PeerID? = nil) {
        _held = held
        (gate, opener) = AsyncStream.makeStream()
        (reached, reachedSignal) = AsyncStream.makeStream()
    }

    func dispatch(_ command: InterfaceCommand) async {
        if case .connect(let pid) = command, lock.withLock({
            if _held == nil { _held = pid }
            return _held == pid
        }) {
            reachedSignal.finish()
            for await _ in gate {}
        }
        await base.dispatch(command)
    }

    func waitUntilHolding() async { for await _ in reached {} }
    func release() { opener.finish() }
}

private struct SocketError: Error {}

private let magic: UInt32 = 764_824_073

private func pid(_ i: Int) -> PeerID { PeerID(host: "10.0.0.\(i)", port: 3001) }

private struct Harness {
    let governor: OutboundGovernor
    let iface: EmulatedInterface
    let clock = ManualClock()

    init(
        promotion: PromotionConfig = .init(),
        discovery: DiscoveryConfig = .init(highWaterMark: 0),
        initiatorOnly: Bool = true,
        interface: (any Interface)? = nil,
        emulated: EmulatedInterface = .init()
    ) async {
        iface = emulated
        governor = OutboundGovernor(
            interface: interface ?? emulated,
            handshakeConfig: .init(networkMagic: magic, initiatorOnly: initiatorOnly),
            discoveryConfig: discovery,
            promotionConfig: promotion,
            now: { [clock] in clock.now }
        )
        await governor.start()
    }

    /// Emit events and wait until the governor has handled them all. The
    /// governor answers a connection that nobody asked for with a disconnect,
    /// which serves as the end marker.
    func emit(_ events: InterfaceEvent...) async {
        for event in events { iface.emit(event) }
        let marker = PeerID(host: "marker-\(UUID())", port: 1)
        iface.emit(.connected(marker))
        for _ in 0..<2_000 {
            let seen = iface.pendingCommands.contains {
                if case .disconnect(marker) = $0 { true } else { false }
            }
            if seen { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the governor did not handle the events")
    }

    func state(_ p: PeerID) async -> PeerState? { await governor.peerSnapshot()[p] }

    /// Bring a dialled peer to `initialized`.
    func accept(_ p: PeerID, version: UInt16 = 15, magic: UInt32 = magic) async {
        await emit(.connected(p), .messageReceived(p, .handshake(.acceptVersion(
            version,
            .nodeToNode(networkMagic: magic, initiatorOnly: false, peerSharing: 1, query: false)
        ))))
    }

    /// Include a peer, dial it and complete its handshake.
    func open(_ p: PeerID) async {
        await governor.includePeer(p)
        await governor.housekeeping()
        await accept(p)
    }

    /// Everything the governor asked for since the last call, for one peer.
    func commands(_ p: PeerID) -> [String] {
        iface.drainCommands().compactMap {
            switch $0 {
            case .connect(p): "connect"
            case .disconnect(p): "disconnect"
            case .send(p, .peerSharing(.shareRequest(let n))): "ask \(n)"
            case .send(p, .peerSharing(.sharePeers(let l))): "share \(l.count)"
            case .send(p, .keepAlive): "keepAlive"
            case .send(p, .handshake): "propose"
            default: nil
            }
        }
    }

    /// Stop the governor and return all events it gave to the application.
    func finish() async -> [String] {
        await governor.stop()
        var all: [String] = []
        for await event in governor.events {
            switch event {
            case .peerConnected(let p, _): all.append("connected \(p.host)")
            case .peerDisconnected(let p, _): all.append("disconnected \(p.host)")
            case .peerBanned(let p, _): all.append("banned \(p.host)")
            case .peersRequested(let p, let n): all.append("requested \(p.host) \(n)")
            default: break
            }
        }
        return all
    }
}

private func addresses(_ count: Int, from start: UInt32 = 0x0B00_0001) -> [PeerAddress] {
    (0..<count).map { .ipv4(addr: start + UInt32($0), port: 3001) }
}

private let shareRequest = AnyMiniProtocolMessage.peerSharing(.shareRequest(amount: 5))

// MARK: - Bans

@Suite("OutboundGovernor — bans take effect at once") struct GovernorBanTests {

    @Test func violationDisconnectsWithoutATickAndLaterMessagesAreIgnored() async {
        let h = await Harness(initiatorOnly: false)
        await h.open(pid(1))
        _ = h.commands(pid(1))

        await h.emit(
            .messageReceived(pid(1), .keepAlive(.keepAliveResponse(cookie: 7))),
            .messageReceived(pid(1), shareRequest)
        )

        #expect(h.commands(pid(1)) == ["disconnect"])
        #expect(await h.state(pid(1))?.promotion == .banned)
        #expect(await h.finish() == ["connected 10.0.0.1", "banned 10.0.0.1"])
    }

    @Test func manualBanDisconnectsWithoutATickAndTheReplyIsNotSent() async {
        let h = await Harness(initiatorOnly: false)
        await h.open(pid(1))
        await h.emit(.messageReceived(pid(1), shareRequest))
        _ = h.commands(pid(1))

        await h.governor.banPeer(pid(1))
        await h.governor.replyPeerShare(pid(1), peers: addresses(2))
        #expect(h.commands(pid(1)) == ["disconnect"])

        await h.emit(.disconnected(pid(1)))
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == [])
        _ = await h.finish()
    }

    @Test func banDuringADialCancelsItAndTheConnectionIsNotUsed() async {
        let h = await Harness()
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["connect"])

        await h.governor.banPeer(pid(1))
        #expect(h.commands(pid(1)) == ["disconnect"])
        // The dial can still succeed just before the interface sees the command.
        await h.emit(.connected(pid(1)))
        #expect(h.commands(pid(1)) == [])
        _ = await h.finish()
    }

    @Test func banSurvivesExcludeAndInclude() async {
        let h = await Harness()
        await h.governor.includePeer(pid(1))
        await h.governor.banPeer(pid(1))
        await h.governor.excludePeer(pid(1))
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        #expect(await h.state(pid(1))?.promotion == .banned)
        #expect(!h.commands(pid(1)).contains("connect"))
        _ = await h.finish()
    }

    @Test func peerWithoutViolationKeepsItsConnection() async {
        let h = await Harness(initiatorOnly: false)
        await h.open(pid(1))
        _ = h.commands(pid(1))
        await h.emit(.messageReceived(pid(1), shareRequest))
        #expect(h.commands(pid(1)) == [])
        #expect(await h.finish() == ["connected 10.0.0.1", "requested 10.0.0.1 5"])
    }
}

// MARK: - Failures

@Suite("OutboundGovernor — failing peers") struct GovernorFailureTests {

    private static let oneSlot = PromotionConfig(maxWarmPeers: 1, maxHotPeers: 1)

    @Test func undecodableBytesBanThePeer() async {
        let h = await Harness()
        await h.open(pid(1))
        await h.emit(
            .errored(pid(1), PeerViolationError(PeerSharingError.unknownMessageTag(9))),
            .disconnected(pid(1))
        )
        #expect(await h.state(pid(1))?.promotion == .banned)
        await h.governor.housekeeping()
        #expect(!h.commands(pid(1)).dropFirst().contains("connect"))
        _ = await h.finish()
    }

    @Test func lostConnectionsGiveUpTheSlotButNeverBanThePeer() async {
        let h = await Harness()
        let errors: [any Error] = [
            SocketError(), NIOInterfaceError(description: "write timed out"),
            MuxError.incompleteFrame, SocketError(),
        ]
        for (index, error) in errors.enumerated() {
            await h.open(pid(1))
            await h.emit(.errored(pid(1), error), .disconnected(pid(1)))
            #expect(await h.state(pid(1))?.promotion == .cold)
            #expect(await h.state(pid(1))?.errorCount == 0)
            #expect(await h.state(pid(1))?.failureCount == UInt32(index + 1))
            h.clock.advance(.seconds(200))
        }
        _ = await h.finish()
    }

    @Test func answeredKeepAliveClearsTheErrorCount() async {
        let h = await Harness()
        for _ in 0..<3 {
            await h.open(pid(1))
            await h.governor.housekeeping()
            await h.emit(.messageReceived(pid(1), .keepAlive(.keepAliveResponse(cookie: 0))))
            await h.emit(
                .errored(pid(1), UnsupportedPeerProtocolError(protocolID: 8)),
                .disconnected(pid(1))
            )
            h.clock.advance(.seconds(200))
        }
        #expect(await h.state(pid(1))?.promotion == .cold)
        #expect(await h.state(pid(1))?.errorCount == 1)
        _ = await h.finish()
    }

    @Test func refusingAddressGivesItsSlotToAWaitingPeerAndIsNeverBanned() async {
        let h = await Harness(promotion: Self.oneSlot)
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        await h.governor.includePeer(pid(2))
        for _ in 0..<5 {
            #expect(h.commands(pid(1)) == ["connect"])
            await h.emit(.errored(pid(1), SocketError()), .disconnected(pid(1)))
            #expect(await h.state(pid(1))?.errorCount == 0)
            #expect(await h.state(pid(1))?.promotion == .cold)
            // Even when both may be tried, the peer without failures is first.
            h.clock.advance(.seconds(500))
            _ = h.iface.drainCommands()
            await h.governor.housekeeping()
            #expect(await h.state(pid(2))?.promotion == .warm)
            // Take the good peer out to try the bad one again.
            await h.governor.excludePeer(pid(2))
            await h.emit(.disconnected(pid(2)))
            _ = h.iface.drainCommands()
            await h.governor.housekeeping()
            await h.governor.includePeer(pid(2))
        }
        _ = await h.finish()
    }

    @Test func retryDelayGrowsAndIsBounded() async {
        let h = await Harness()
        await h.governor.includePeer(pid(1))
        for seconds in [5, 10, 20, 40, 80, 160, 160] {
            await h.governor.housekeeping()
            #expect(h.commands(pid(1)).contains("connect"))
            await h.emit(.errored(pid(1), SocketError()), .disconnected(pid(1)))
            h.clock.advance(.seconds(seconds) - .milliseconds(1))
            _ = h.commands(pid(1))
            await h.governor.housekeeping()
            #expect(h.commands(pid(1)) == [])
            h.clock.advance(.milliseconds(1))
        }
        _ = await h.finish()
    }

    @Test func demotedPeerLetsAWaitingPeerIn() async {
        let h = await Harness(promotion: Self.oneSlot)
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        await h.governor.includePeer(pid(2))
        _ = h.commands(pid(1))
        await h.governor.demotePeer(pid(1))
        #expect(h.commands(pid(1)) == ["disconnect"])
        await h.governor.housekeeping()
        #expect(h.commands(pid(2)) == ["connect"])
        _ = await h.finish()
    }

    @Test func demotionDoesNotShortenALongerWait() async {
        let h = await Harness()
        await h.governor.includePeer(pid(1))
        for _ in 0..<3 {                           // the last wait is 20 s
            h.clock.advance(.seconds(200))
            await h.governor.housekeeping()
            await h.emit(.errored(pid(1), SocketError()), .disconnected(pid(1)))
        }
        await h.governor.demotePeer(pid(1))
        _ = h.commands(pid(1))
        h.clock.advance(.seconds(19))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == [])
        h.clock.advance(.seconds(1))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["connect"])
        _ = await h.finish()
    }

    @Test func peerThatStartsItsOwnProtocolsOnATwoWayConnectionIsNotBanned() async {
        for initiatorOnly in [false, true] {
            let h = await Harness(initiatorOnly: initiatorOnly)
            for _ in 0..<3 {
                await h.open(pid(1))
                await h.emit(
                    .errored(pid(1), UnsupportedPeerProtocolError(protocolID: 8)),
                    .disconnected(pid(1))
                )
                h.clock.advance(.seconds(200))
            }
            // After it was told that we are initiator-only it is at fault.
            #expect(await h.state(pid(1))?.promotion == (initiatorOnly ? .banned : .cold))
            _ = await h.finish()
        }
    }
}

// MARK: - Connection identity

@Suite("OutboundGovernor — stale commands and events") struct GovernorStaleTests {

    @Test func lateErrorAfterDisconnectDoesNotStopRedialling() async {
        let h = await Harness()
        await h.open(pid(1))
        await h.governor.housekeeping()
        await h.emit(.messageReceived(pid(1), .keepAlive(.keepAliveResponse(cookie: 0))))
        _ = h.commands(pid(1))
        await h.emit(.disconnected(pid(1)), .errored(pid(1), SocketError()))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["connect"])
        #expect(await h.state(pid(1))?.errorCount == 0)
        _ = await h.finish()
    }

    @Test func excludeDuringADialCancelsItAndTheConnectionIsNotAnnounced() async {
        let h = await Harness()
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        _ = h.commands(pid(1))
        await h.governor.excludePeer(pid(1))
        await h.accept(pid(1))
        #expect(h.commands(pid(1)) == ["disconnect"])
        #expect(await h.state(pid(1)) == nil)
        #expect(await h.finish() == [])
    }

    @Test func eventsOfTheOldConnectionDoNotReachAPeerThatIsIncludedAgain() async {
        let h = await Harness()
        await h.open(pid(1))
        await h.governor.excludePeer(pid(1))
        await h.governor.includePeer(pid(1))
        _ = h.commands(pid(1))

        // The old connection is still being closed, so there is no dial yet.
        await h.governor.housekeeping()
        await h.emit(
            .messageReceived(pid(1), .keepAlive(.keepAliveResponse(cookie: 3))),
            .errored(pid(1), SocketError())
        )
        #expect(h.commands(pid(1)) == [])
        #expect(await h.state(pid(1))?.violation == false)
        #expect(await h.state(pid(1))?.failureCount == 0)

        await h.emit(.disconnected(pid(1)))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["connect"])
        _ = await h.finish()
    }

    @Test func connectionOfAnUnknownPeerIsClosed() async {
        let h = await Harness()
        await h.emit(.connected(pid(9)))
        #expect(h.commands(pid(9)) == ["disconnect"])
        _ = await h.finish()
    }

    @Test(arguments: [true, false])
    func dialThatStillWaitsIsNeverMadeForAnExcludedOrBannedPeer(excluded: Bool) async {
        let iface = HeldInterface()
        let h = await Harness(interface: iface, emulated: iface.base)
        for i in 1...2 { await h.governor.includePeer(pid(i)) }
        let first = Task { await h.governor.housekeeping() }
        await iface.waitUntilHolding()

        let waiting = iface.held == pid(1) ? pid(2) : pid(1)
        if excluded {
            await h.governor.excludePeer(waiting)
        } else {
            await h.governor.banPeer(waiting)
        }
        #expect(h.commands(waiting) == ["disconnect"])
        iface.release()
        await first.value
        #expect(h.commands(waiting) == [])

        if excluded {
            // Nothing is left to close, so the peer can be dialled again.
            await h.governor.includePeer(waiting)
            await h.governor.housekeeping()
            #expect(h.commands(waiting) == ["connect"])
        }
        _ = await h.finish()
    }

    @Test func slowDialDelaysOnlyItsOwnPeer() async {
        let iface = HeldInterface(holding: pid(1))
        let h = await Harness(interface: iface, emulated: iface.base)
        await h.governor.includePeer(pid(1))
        let first = Task { await h.governor.housekeeping() }
        await iface.waitUntilHolding()

        // Commands for the held peer wait behind its dial.
        await h.governor.excludePeer(pid(1))
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == [])
        // Other peers are not delayed.
        await h.open(pid(2))
        #expect(h.commands(pid(2)) == ["connect", "propose"])

        iface.release()
        await first.value
        #expect(h.commands(pid(1)) == ["connect", "disconnect"])
        await h.emit(.disconnected(pid(1)))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["connect"])
        _ = await h.finish()
    }

    @Test func overlappingPassesAskOnceAndBanNobody() async {
        let iface = HeldInterface(holding: pid(9))
        let h = await Harness(
            discovery: .init(highWaterMark: 50), interface: iface, emulated: iface.base
        )
        let good = (1...8).map(pid)
        for p in good { await h.governor.includePeer(p) }
        await h.governor.housekeeping()
        for p in good { await h.accept(p) }
        _ = h.iface.drainCommands()

        await h.governor.includePeer(pid(9))
        let first = Task { await h.governor.housekeeping() }
        await iface.waitUntilHolding()
        await h.governor.housekeeping()
        iface.release()
        await first.value

        let requests = h.iface.drainCommands().filter {
            if case .send(_, .peerSharing(.shareRequest)) = $0 { true } else { false }
        }
        #expect(requests.count == good.count)
        for p in good {
            await h.emit(.messageReceived(p, .peerSharing(.sharePeers([]))))
        }
        await h.governor.housekeeping()
        #expect(await h.governor.promotionCounts().banned == 0)
        _ = await h.finish()
    }

    @Test func newConnectionGetsItsMessagesWhenTheOldOneClosedDuringAPass() async {
        let iface = HeldInterface(holding: pid(9))
        let h = await Harness(
            discovery: .init(highWaterMark: 50), interface: iface, emulated: iface.base
        )
        let good = (1...8).map(pid)
        for p in good { await h.governor.includePeer(p) }
        await h.governor.housekeeping()
        for p in good { await h.accept(p) }
        _ = h.iface.drainCommands()

        await h.governor.includePeer(pid(9))
        let first = Task { await h.governor.housekeeping() }
        await iface.waitUntilHolding()
        // Close a connection whose messages of this pass still wait. They must
        // not be sent any more.
        let given = h.iface.drainCommands()
        let waiting = good.first { p in
            !given.contains { if case .send(p, _) = $0 { true } else { false } }
        }
        if let waiting {
            await h.emit(.disconnected(waiting))
            #expect(h.commands(waiting) == [])
        }
        for p in good where p != waiting { await h.emit(.disconnected(p)) }
        iface.release()
        await first.value
        h.clock.advance(.seconds(200))
        await h.governor.housekeeping()
        for p in good { await h.accept(p) }
        _ = h.iface.drainCommands()
        await h.governor.housekeeping()
        let sent = h.iface.drainCommands()
        for p in good {
            #expect(sent.contains { if case .send(p, .keepAlive) = $0 { true } else { false } })
            #expect(sent.contains { if case .send(p, .peerSharing) = $0 { true } else { false } })
        }
        _ = await h.finish()
    }
}

// MARK: - Include

@Suite("OutboundGovernor — including known peers") struct GovernorIncludeTests {

    @Test func includingAHotPeerAgainKeepsItsConnection() async {
        let h = await Harness(promotion: .init(maxWarmPeers: 1, maxHotPeers: 1))
        await h.open(pid(1))                       // warm → hot
        await h.governor.housekeeping()
        await h.governor.includePeer(pid(2))
        await h.governor.housekeeping()            // takes the only warm slot
        _ = h.commands(pid(1))

        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        #expect(await h.state(pid(1))?.promotion == .hot)
        #expect(!h.commands(pid(1)).contains("disconnect"))
        #expect(await h.governor.promotionCounts() == (cold: 0, warm: 1, hot: 1, banned: 0))
        _ = await h.finish()
    }

    @Test func excludedPeerFreesItsSlotAndIsDialledAfterInclude() async {
        let h = await Harness(promotion: .init(maxWarmPeers: 1, maxHotPeers: 1))
        await h.open(pid(1))
        await h.governor.excludePeer(pid(1))
        #expect(await h.governor.promotionCounts() == (cold: 0, warm: 0, hot: 0, banned: 0))
        await h.emit(.disconnected(pid(1)))
        _ = h.commands(pid(1))
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["connect"])
        _ = await h.finish()
    }
}

// MARK: - Silence

@Suite("OutboundGovernor — silent peers") struct GovernorTimeoutTests {

    @Test func silentPeersLoseTheirSlotsToAWaitingPeer() async {
        let h = await Harness(promotion: .init(maxWarmPeers: 1, maxHotPeers: 1))
        await h.open(pid(1))
        await h.governor.housekeeping()            // hot, probe sent
        await h.governor.includePeer(pid(2))
        await h.governor.housekeeping()
        await h.emit(.connected(pid(2)))           // never answers the proposal
        await h.governor.includePeer(pid(3))

        h.clock.advance(.seconds(10))
        await h.governor.housekeeping()
        #expect(await h.state(pid(2))?.promotion == .warm)   // at the limit, not over it
        _ = h.iface.drainCommands()

        h.clock.advance(.milliseconds(1))
        await h.governor.housekeeping()
        let commands = h.iface.drainCommands()
        #expect(commands.contains { if case .disconnect(pid(2)) = $0 { true } else { false } })
        #expect(commands.contains { if case .connect(pid(3)) = $0 { true } else { false } })
        #expect(await h.state(pid(1))?.promotion == .hot)

        h.clock.advance(.seconds(50))
        await h.accept(pid(3))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["disconnect"])
        #expect(await h.state(pid(1))?.promotion != .hot)
        #expect(await h.state(pid(1))?.errorCount == 0)
        await h.governor.housekeeping()
        #expect(await h.state(pid(3))?.promotion == .hot)
        _ = await h.finish()
    }

    @Test func peerThatAnswersInTimeIsKept() async {
        let h = await Harness()
        await h.open(pid(1))
        for cookie in 0..<5 {
            await h.governor.housekeeping()
            h.clock.advance(.seconds(59))
            await h.emit(.messageReceived(
                pid(1), .keepAlive(.keepAliveResponse(cookie: UInt16(cookie)))
            ))
        }
        #expect(await h.state(pid(1))?.promotion == .hot)
        #expect(!h.commands(pid(1)).contains("disconnect"))
        _ = await h.finish()
    }

    @Test func unansweredShareRequestTimesOut() async {
        let h = await Harness(discovery: .init(highWaterMark: 10))
        await h.open(pid(1))
        await h.governor.housekeeping()
        await h.emit(.messageReceived(pid(1), .keepAlive(.keepAliveResponse(cookie: 0))))
        _ = h.commands(pid(1))
        h.clock.advance(.seconds(61))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)) == ["disconnect"])
        _ = await h.finish()
    }
}

// MARK: - Peer sharing

@Suite("OutboundGovernor — share requests from peers") struct GovernorShareRequestTests {

    @Test func secondRequestWithoutAReplyIsAViolationAndALateReplyDoesNotHelp() async {
        let h = await Harness(initiatorOnly: false)
        await h.open(pid(1))
        await h.emit(
            .messageReceived(pid(1), shareRequest), .messageReceived(pid(1), shareRequest)
        )
        await h.governor.replyPeerShare(pid(1), peers: addresses(1))
        await h.emit(.messageReceived(pid(1), shareRequest))
        #expect(!h.commands(pid(1)).contains("share 1"))
        #expect(await h.finish()
            == ["connected 10.0.0.1", "requested 10.0.0.1 5", "banned 10.0.0.1"])
    }

    @Test func requestAfterTheReplyIsAcceptedAndTheReplyIsShortened() async {
        let h = await Harness(initiatorOnly: false)
        await h.open(pid(1))
        _ = h.commands(pid(1))
        for _ in 0..<2 {
            await h.emit(.messageReceived(pid(1), shareRequest))
            await h.governor.replyPeerShare(pid(1), peers: addresses(9))
            await h.governor.replyPeerShare(pid(1), peers: addresses(9))   // none due
        }
        #expect(h.commands(pid(1)) == ["share 5", "share 5"])
        #expect(await h.state(pid(1))?.promotion == .hot)
        _ = await h.finish()
    }

    @Test(arguments: [AnyMiniProtocolMessage.peerSharing(.done), shareRequest])
    func nothingMayFollowTheEndOfSharing(second: AnyMiniProtocolMessage) async {
        let h = await Harness(initiatorOnly: false)
        let done = AnyMiniProtocolMessage.peerSharing(.done)
        await h.open(pid(1))
        await h.emit(.messageReceived(pid(1), done))
        #expect(await h.state(pid(1))?.promotion == .hot)

        // A new connection starts afresh.
        await h.emit(.disconnected(pid(1)))
        h.clock.advance(.seconds(200))
        await h.governor.housekeeping()
        await h.accept(pid(1))
        await h.emit(.messageReceived(pid(1), done))
        #expect(await h.governor.promotionCounts().banned == 0)

        await h.emit(.messageReceived(pid(1), second))
        #expect(await h.governor.promotionCounts().banned == 1)
        #expect(h.commands(pid(1)).last == "disconnect")
        _ = await h.finish()
    }

    @Test func requestIsRefusedWhenPeerSharingWasNotOffered() async {
        let h = await Harness(initiatorOnly: true)
        await h.open(pid(1))
        await h.emit(.messageReceived(pid(1), shareRequest))
        #expect(await h.finish() == ["connected 10.0.0.1", "banned 10.0.0.1"])
    }
}

@Suite("OutboundGovernor — share replies from peers") struct GovernorShareReplyTests {

    private func reply(_ count: Int, from start: UInt32 = 0x0B00_0001) -> AnyMiniProtocolMessage {
        .peerSharing(.sharePeers(addresses(count, from: start)))
    }

    @Test(arguments: [(5, 5, false), (6, 0, true), (1_000, 0, true)])
    func replyMayNotExceedTheRequest(count: Int, pooled: Int, banned: Bool) async {
        let h = await Harness(discovery: .init(highWaterMark: 5))
        await h.open(pid(1))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)).contains("ask 5"))
        await h.emit(.messageReceived(pid(1), reply(count)))
        #expect(await h.governor.discoveredPeers().count == pooled)
        #expect(await h.governor.promotionCounts().banned == (banned ? 1 : 0))
        _ = await h.finish()
    }

    @Test func poolStaysAtTheMarkAndOthersAreAskedAfterADrain() async {
        let h = await Harness(discovery: .init(highWaterMark: 5))
        for i in 1...2 { await h.governor.includePeer(pid(i)) }
        await h.governor.housekeeping()
        for i in 1...2 { await h.accept(pid(i)) }
        await h.governor.housekeeping()            // both are asked for 5
        await h.emit(
            .messageReceived(pid(1), reply(5)),
            .messageReceived(pid(2), reply(5, from: 0x0C00_0001))
        )
        #expect(await h.governor.discoveredPeers().count == 5)
        #expect(await h.governor.promotionCounts().banned == 0)

        await h.open(pid(3))
        _ = h.iface.drainCommands()
        await h.governor.housekeeping()
        #expect(!h.commands(pid(3)).contains("ask 5"))
        #expect(await h.governor.drainDiscoveredPeers(3).count == 3)
        await h.governor.housekeeping()
        #expect(h.commands(pid(3)).contains("ask 3"))
        _ = await h.finish()
    }

    @Test func undiallableAddressesAreDroppedAndTheRequestCanBeLimited() async {
        let h = await Harness(discovery: .init(highWaterMark: 50, maxPeersPerRequest: 2))
        await h.open(pid(1))
        await h.governor.housekeeping()
        #expect(h.commands(pid(1)).contains("ask 2"))
        await h.emit(.messageReceived(pid(1), .peerSharing(.sharePeers([
            .ipv4(addr: 1, port: 0), .ipv4(addr: 1, port: 1),
        ]))))
        #expect(await h.governor.discoveredPeers().map(\.port) == [1])
        _ = await h.finish()
    }
}

// MARK: - Handshake

@Suite("OutboundGovernor — accepted version data") struct GovernorHandshakeCheckTests {

    @Test(arguments: [(15, 2), (7, magic), (999, 2), (0, magic)] as [(UInt16, UInt32)])
    func foreignVersionOrNetworkIsBannedAndNotAnnounced(version: UInt16, network: UInt32) async {
        let h = await Harness()
        await h.governor.includePeer(pid(1))
        await h.governor.housekeeping()
        _ = h.commands(pid(1))
        await h.accept(pid(1), version: version, magic: network)
        #expect(h.commands(pid(1)) == ["propose", "disconnect"])
        #expect(await h.state(pid(1))?.promotion == .banned)
        #expect(await h.finish() == ["banned 10.0.0.1"])
    }

    @Test func interfaceThatNegotiatesItselfIsCheckedToo() async {
        let h = await Harness()
        for i in 1...2 { await h.governor.includePeer(pid(i)) }
        await h.governor.housekeeping()
        func negotiated(_ network: UInt32) -> NegotiatedVersion {
            NegotiatedVersion(version: 15, versionData: .nodeToNode(
                networkMagic: network, initiatorOnly: false, peerSharing: 0, query: false
            ))
        }
        await h.emit(.initialized(pid(1), negotiated(magic)), .initialized(pid(2), negotiated(2)))
        #expect(await h.finish() == ["connected 10.0.0.1", "banned 10.0.0.2"])
    }
}
