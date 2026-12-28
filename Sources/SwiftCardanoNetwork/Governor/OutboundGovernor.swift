import Foundation
import Logging

/// Multi-peer outbound governor.
///
/// `OutboundGovernor` is the §3.11.5-style controller that sits above the
/// per-protocol clients. It tracks `[PeerID: PeerState]` for every peer the
/// application has registered, drives Cold→Warm→Hot transitions through the
/// configured `PromotionConfig`, runs peer-sharing requests via
/// `DiscoveryBehavior`, manages handshake + keepalive lifecycles, and emits
/// connect/disconnect commands through a pluggable `Interface`.
///
/// The governor is **additive**: the existing `CardanoNode.connectToNode`
/// facade remains the right tool for single-peer flows. Use the governor
/// when you need to hold many peers concurrently and reason about peer
/// quality across the set.
///
/// ## Usage
///
/// ```swift
/// let interface = NIOInterface(...)            // or EmulatedInterface in tests
/// let governor = OutboundGovernor(
///     interface: interface,
///     handshakeConfig: HandshakeBehaviorConfig(networkMagic: 764_824_073)
/// )
/// await governor.start()
///
/// for seed in seedPeers { await governor.includePeer(seed) }
///
/// Task.detached {
///     while !Task.isCancelled {
///         try? await Task.sleep(nanoseconds: 60_000_000_000)
///         await governor.housekeeping()
///     }
/// }
///
/// for await event in governor.events {
///     // ... react to peer lifecycle ...
/// }
/// ```
///
/// ## Architectural notes (vs. pallas-network2)
///
/// - The governor is an `actor`, so external mutations (`includePeer`,
///   `banPeer`, etc.) and Interface event consumption are serialised
///   without explicit locking. Pallas's `Manager` impls `Stream`; we expose
///   `events: AsyncStream<GovernorEvent>` instead.
/// - Sub-behaviors are stored as concrete properties (not `[any
///   PeerVisitor]`) to avoid existential-mutation friction in Swift 6.
/// - The visitor pipeline order — Handshake → KeepAlive →
///   PeerSharingResponder → Discovery → Promotion → Connection — is fixed.
/// - Inbound `MsgShareRequest` (responder side) is recorded in
///   `state.inboundPeerSharingRequest` instead of being applied to the
///   shared `PeerSharingState` machine so it cannot collide with our own
///   outbound requests.
/// - Every decision, including the state change of an outgoing message, is made
///   before the first suspension. Overlapping calls therefore never see a
///   half-applied pass, and a housekeeping call needs no lock.
/// - Commands wait in one queue per peer. Each carries the number of the
///   connection it was made for and is dropped if that connection is gone.
public actor OutboundGovernor {

    // MARK: - State

    private var peers: [PeerID: PeerState] = [:]
    private let interface: any Interface

    // Sub-behaviors (concrete to dodge existential `mutating` friction)
    private var handshakeBehavior:    HandshakeBehavior
    private var keepAliveBehavior:    KeepAliveBehavior
    private var peerSharingResponder: PeerSharingResponderBehavior
    private var discoveryBehavior:    DiscoveryBehavior
    private var promotionBehavior:    PromotionBehavior
    private var connectionBehavior:   ConnectionBehavior

    private var outboundQueue = OutboundQueue()

    /// A command together with the connection it was made for.
    private struct QueuedCommand {
        let command: InterfaceCommand
        let connectionID: UInt64
    }

    /// Commands that are decided but not yet given to the interface.
    private var commandQueues: [PeerID: [QueuedCommand]] = [:]
    /// Peers whose queue is being emptied by some call.
    private var delivering: Set<PeerID> = []
    /// Excluded peers whose last connection has not been reported as closed.
    /// Events for them belong to that old connection.
    private var closing: Set<PeerID> = []
    private var lastConnectionID: UInt64 = 0

    private let timeouts: GovernorTimeouts
    private let now: @Sendable () -> ContinuousClock.Instant
    private let logger = LoggerFactory.logger(subsystem: "governor")

    private let eventsContinuation: AsyncStream<GovernorEvent>.Continuation

    /// Public stream of governor events. Consume from a single task — the
    /// stream's continuation is shared across the whole governor lifetime.
    public nonisolated let events: AsyncStream<GovernorEvent>

    private var eventLoopTask: Task<Void, Never>?

    // MARK: - Init

    public init(
        interface: any Interface,
        handshakeConfig: HandshakeBehaviorConfig,
        discoveryConfig: DiscoveryConfig = .init(),
        promotionConfig: PromotionConfig = .init(),
        timeouts: GovernorTimeouts = .init()
    ) {
        self.init(
            interface: interface,
            handshakeConfig: handshakeConfig,
            discoveryConfig: discoveryConfig,
            promotionConfig: promotionConfig,
            timeouts: timeouts,
            now: { ContinuousClock.now }
        )
    }

    /// `now` lets tests move the time forward without waiting.
    init(
        interface: any Interface,
        handshakeConfig: HandshakeBehaviorConfig,
        discoveryConfig: DiscoveryConfig = .init(),
        promotionConfig: PromotionConfig = .init(),
        timeouts: GovernorTimeouts = .init(),
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.interface = interface
        self.timeouts = timeouts
        self.now = now
        self.handshakeBehavior    = HandshakeBehavior(config: handshakeConfig)
        self.keepAliveBehavior    = KeepAliveBehavior()
        self.peerSharingResponder = PeerSharingResponderBehavior()
        self.discoveryBehavior    = DiscoveryBehavior(config: discoveryConfig)
        self.promotionBehavior    = PromotionBehavior(config: promotionConfig)
        self.connectionBehavior   = ConnectionBehavior()

        var captured: AsyncStream<GovernorEvent>.Continuation!
        self.events = AsyncStream { captured = $0 }
        self.eventsContinuation = captured
    }

    // MARK: - Lifecycle

    /// Start the inbound-event consumer. Idempotent.
    public func start() {
        guard eventLoopTask == nil else { return }
        eventLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.runInboundLoop()
        }
    }

    /// Stop the inbound-event consumer and finish the public events stream.
    public func stop() {
        eventLoopTask?.cancel()
        eventLoopTask = nil
        eventsContinuation.finish()
    }

    private func runInboundLoop() async {
        for await event in interface.events {
            await handleInterfaceEvent(event)
        }
    }

    // MARK: - Public API

    /// Register a peer with the governor. If unknown, it enters the
    /// registry as `.cold/.new` and `PromotionBehavior` may promote it on
    /// the next housekeeping tick. If banned, it stays banned. A peer that is
    /// already registered keeps its tier, state and connection.
    public func includePeer(_ pid: PeerID) async {
        if peers[pid] == nil {
            var state = PeerState()
            state.awaitingClose = closing.contains(pid)
            peers[pid] = state
        }
        runVisitorsForPeer(pid) { v, state, queue in
            v.discovered(pid, &state, &queue)
        }
        await flushOutbound()
    }

    /// Remove a peer from the registry and free its slot. Ends its connection,
    /// also one that is still being dialled. The peer's `errorCount` is
    /// dropped; a subsequent `includePeer` will start fresh. A ban is kept.
    public func excludePeer(_ pid: PeerID) async {
        guard let state = peers.removeValue(forKey: pid) else { return }
        promotionBehavior.forget(pid)
        switch state.connection {
        case .connecting, .connected, .initialized, .errored:
            closing.insert(pid)
        case .new, .disconnected:
            break
        }
        outboundQueue.push(.disconnect(pid))
        await flushOutbound()
    }

    /// Manually ban a peer. The peer is disconnected at once, its messages are
    /// ignored from now on, and it is never re-promoted on rediscovery.
    public func banPeer(_ pid: PeerID) async {
        guard var state = peers[pid], state.promotion != .banned else { return }
        promotionBehavior.banPeer(pid, &state)
        peers[pid] = state
        outboundQueue.push(.peerBanned(pid, reason: .manual))
        CardanoMetrics
            .counter(
                CardanoMetrics.governorPeersBannedTotal,
                dimensions: [(CardanoMetrics.Dimension.reason, "manual")]
            )
            .increment()
        runVisitorsForPeer(pid) { v, st, q in v.tagged(pid, &st, &q) }
        await flushOutbound()
    }

    /// Demote a peer back to cold and disconnect it. It is not promoted again
    /// before `PromotionConfig.retryDelay` has passed, so that a waiting peer
    /// can take its slot. No-op if banned.
    public func demotePeer(_ pid: PeerID) async {
        guard var state = peers[pid], state.promotion != .banned else { return }
        promotionBehavior.demotePeer(pid, &state)
        // A longer wait after earlier failures is kept.
        let earliest = now() + promotionBehavior.config.retryDelay
        state.retryAfter = max(earliest, state.retryAfter ?? earliest)
        peers[pid] = state
        runVisitorsForPeer(pid) { v, st, q in v.tagged(pid, &st, &q) }
        await flushOutbound()
    }

    /// Application's response to a `peersRequested` event. Sends
    /// `MsgSharePeers(peers)` on the responder side of the peer-sharing
    /// mini-protocol, shortened to the number that the peer asked for. No-op
    /// if the peer is unknown or banned, or if no reply is due on its current
    /// connection.
    public func replyPeerShare(_ pid: PeerID, peers: [PeerAddress]) async {
        guard let state = self.peers[pid], state.isServed, state.isInitialized,
              let amount = state.shareReplyDue else { return }
        outboundQueue.push(.send(pid, .peerSharing(.sharePeers(Array(peers.prefix(Int(amount)))))))
        await flushOutbound()
    }

    /// Run a single housekeeping pass over every tracked peer. The
    /// application is expected to call this periodically — there is no
    /// internal timer.
    ///
    /// Peers that did not answer within `GovernorTimeouts` are dropped here.
    /// Peers with fewer failures come first, so they get free slots before a
    /// peer that keeps failing. Overlapping calls are safe.
    public func housekeeping() async {
        let time = now()
        for pid in peers.keys {
            if let retryAfter = peers[pid]?.retryAfter, retryAfter <= time {
                peers[pid]?.retryAfter = nil
            }
            dropIfSilent(pid, at: time)
        }
        let order = peers.sorted { $0.value.failureCount < $1.value.failureCount }.map(\.key)
        for pid in order {
            runVisitorsForPeer(pid) { v, state, queue in
                v.housekeeping(pid, &state, &queue)
            }
        }
        await flushOutbound()
    }

    /// Snapshot of the entire peer registry. Useful for tests and dashboards.
    public func peerSnapshot() -> [PeerID: PeerState] { peers }

    /// Number of peers currently in the cold/warm/hot/banned sets.
    public func promotionCounts() -> (cold: Int, warm: Int, hot: Int, banned: Int) {
        (
            promotionBehavior.coldPeers.count,
            promotionBehavior.warmPeers.count,
            promotionBehavior.hotPeers.count,
            promotionBehavior.bannedPeers.count
        )
    }

    /// Snapshot of the peer-sharing discovery pool — peers we have learned
    /// about via `MsgSharePeers` and not yet drained for connection.
    public func discoveredPeers() -> Set<PeerID> {
        discoveryBehavior.discovered
    }

    /// Remove up to `count` peers from the discovery pool and return them.
    /// This makes room, so that further peers are asked for addresses.
    public func drainDiscoveredPeers(_ count: Int) -> Set<PeerID> {
        discoveryBehavior.drainNewPeers(count)
    }

    // MARK: - Failures

    /// Give up the peer's warm or hot slot after a failed connection and hold
    /// the peer back for a time that grows with each failure.
    private func recordFailure(_ state: inout PeerState, of pid: PeerID) {
        guard state.promotion != .banned else { return }
        if state.failureCount < .max { state.failureCount += 1 }
        promotionBehavior.demotePeer(pid, &state)
        state.retryAfter = now()
            + promotionBehavior.config.retryDelay(afterFailures: state.failureCount)
    }

    /// Mark the connection as failed if an answer is overdue. The connection
    /// behavior then disconnects it in the same housekeeping pass.
    private func dropIfSilent(_ pid: PeerID, at time: ContinuousClock.Instant) {
        guard var state = peers[pid], state.isServed else { return }
        let waits: [(PeerTimeoutError.Wait, ContinuousClock.Instant?, Duration)] = [
            (.handshake, state.handshakeSentAt, timeouts.handshake),
            (.keepAlive, state.keepAliveSentAt, timeouts.keepAliveReply),
            (.peerSharing, state.peerSharingSentAt, timeouts.peerSharingReply),
        ]
        guard let overdue = waits.first(where: { _, sentAt, limit in
            sentAt.map { time - $0 > limit } ?? false
        }) else { return }

        logger.warning(
            "peer did not answer in time",
            metadata: ["peer": "\(pid)", "protocol": "\(overdue.0.rawValue)"]
        )
        state.connection = .errored(PeerTimeoutError(overdue.0))
        recordFailure(&state, of: pid)
        peers[pid] = state
    }

    // MARK: - Visitor invocation

    /// Run a hook on every visitor for one peer, in the canonical order:
    /// Handshake → KeepAlive → PeerSharingResponder → Discovery → Promotion
    /// → Connection. Visitors share the governor's `outboundQueue`.
    private func runVisitorsForPeer(
        _ pid: PeerID,
        _ hook: (inout any PeerVisitor, inout PeerState, inout OutboundQueue) -> Void
    ) {
        guard var state = peers[pid] else { return }

        var v1: any PeerVisitor = handshakeBehavior
        hook(&v1, &state, &outboundQueue)
        handshakeBehavior = v1 as! HandshakeBehavior

        var v2: any PeerVisitor = keepAliveBehavior
        hook(&v2, &state, &outboundQueue)
        keepAliveBehavior = v2 as! KeepAliveBehavior

        var v3: any PeerVisitor = peerSharingResponder
        hook(&v3, &state, &outboundQueue)
        peerSharingResponder = v3 as! PeerSharingResponderBehavior

        var v4: any PeerVisitor = discoveryBehavior
        hook(&v4, &state, &outboundQueue)
        discoveryBehavior = v4 as! DiscoveryBehavior

        var v5: any PeerVisitor = promotionBehavior
        hook(&v5, &state, &outboundQueue)
        promotionBehavior = v5 as! PromotionBehavior

        var v6: any PeerVisitor = connectionBehavior
        hook(&v6, &state, &outboundQueue)
        connectionBehavior = v6 as! ConnectionBehavior

        peers[pid] = state
    }

    // MARK: - Interface events

    private func handleInterfaceEvent(_ event: InterfaceEvent) async {
        switch event {
        case .connected(let pid):
            handleConnected(pid)

        case .initialized(let pid, let neg):
            // Defensive: if the interface auto-handshakes (it shouldn't), let
            // the governor reflect that, after the same checks.
            guard var state = peers[pid], !closing.contains(pid) else {
                handleConnected(pid)
                break
            }
            guard ConnectionBehavior.isOpening(state) else { break }
            state.connection = .connected
            state.negotiatedVersion = neg
            state.handshake = .accepted
            state.handshakeSentAt = nil
            peers[pid] = state
            runInboundVisitors(pid)

        case .messageReceived(let pid, let msg):
            // Messages can still arrive after a ban, a demotion or an error.
            guard peers[pid]?.isServed == true else { break }
            applyInbound(pid, msg)
            runInboundVisitors(pid)

        case .errored(let pid, let err):
            handleErrored(pid, err)

        case .disconnected(let pid):
            handleDisconnected(pid)
        }

        await flushOutbound()
    }

    private func handleConnected(_ pid: PeerID) {
        guard var state = peers[pid] else {
            // Nobody tracks this connection. For a peer in `closing` the
            // disconnect has already been issued.
            if !closing.contains(pid) { outboundQueue.push(.disconnect(pid)) }
            return
        }
        guard !state.awaitingClose, case .connecting = state.connection else { return }
        state.connection = .connected
        peers[pid] = state
        runVisitorsForPeer(pid) { v, s, q in v.connected(pid, &s, &q) }
    }

    private func handleErrored(_ pid: PeerID, _ err: any Error) {
        // An error of a connection that is already finished changes nothing.
        guard var state = peers[pid], !state.awaitingClose else { return }
        switch state.connection {
        case .connecting, .connected, .initialized: break
        case .new, .disconnected, .errored: return
        }

        // Only what the peer's bytes prove counts towards a ban. Resets,
        // timeouts and failed dials also happen to good peers, for example
        // when they restart or when our own network is down.
        if isViolation(err) {
            state.violation = true
        } else if err is UnsupportedPeerProtocolError, handshakeBehavior.config.initiatorOnly {
            // On a two-way connection the peer is not at fault: we offered it
            // without having every responder.
            if state.errorCount < .max { state.errorCount += 1 }
        }
        state.connection = .errored(err)
        peers[pid] = state
        runVisitorsForPeer(pid) { v, s, q in v.errored(pid, &s, &q) }
        recordFailureIfErrored(pid)
    }

    private func isViolation(_ err: any Error) -> Bool {
        // A segment that is cut short means the connection was lost.
        if case MuxError.incompleteFrame = err { return false }
        return err is PeerViolationError || err is MuxError || err is CBORError
    }

    private func handleDisconnected(_ pid: PeerID) {
        let wasExcluded = closing.remove(pid) != nil
        guard var state = peers[pid] else { return }
        if wasExcluded {
            // The old connection of a peer that was included again.
            state.awaitingClose = false
            peers[pid] = state
            return
        }

        var reason: String?
        switch state.connection {
        case .new, .disconnected:
            return
        case .errored(let err):
            reason = "\(err)"
        case .connecting, .connected, .initialized:
            // The peer hung up before it was of any use.
            if !state.awaitingClose, !state.hasAnsweredKeepAlive {
                recordFailure(&state, of: pid)
            }
        }
        state.connection = .disconnected
        state.resetForReconnect()
        peers[pid] = state
        runVisitorsForPeer(pid) { v, s, q in v.disconnected(pid, &s, &q) }
        outboundQueue.push(.peerDisconnected(pid, reason: reason))
    }

    private func runInboundVisitors(_ pid: PeerID) {
        runVisitorsForPeer(pid) { v, s, q in v.inboundMessage(pid, &s, &q) }
        recordFailureIfErrored(pid)
    }

    private func recordFailureIfErrored(_ pid: PeerID) {
        guard var state = peers[pid], case .errored = state.connection else { return }
        recordFailure(&state, of: pid)
        peers[pid] = state
    }

    // MARK: - Apply layer (inbound)

    /// Advance the appropriate per-protocol state machine and populate the
    /// bookkeeping fields visitors expect to see.
    private func applyInbound(_ pid: PeerID, _ message: AnyMiniProtocolMessage) {
        guard var state = peers[pid] else { return }
        state.lastSeen = Date()

        switch message {
        case .handshake(let m):
            applyInboundHandshake(m, state: &state)
        case .keepAlive(let m):
            applyInboundKeepAlive(m, state: &state)
        case .peerSharing(let m):
            applyInboundPeerSharing(m, state: &state)
        case .chainSync(let m):
            do { state.chainSync = try state.chainSync.afterReceive(m) }
            catch { state.violation = true }
        case .blockFetch(let m):
            do { state.blockFetch = try state.blockFetch.afterReceive(m) }
            catch { state.violation = true }
        case .txSubmission2(let m):
            do { state.txSubmission = try state.txSubmission.afterReceive(m) }
            catch { state.violation = true }
        }

        peers[pid] = state
    }

    private func applyInboundHandshake(_ m: HandshakeMessage, state: inout PeerState) {
        // Capture the reason BEFORE advancing the state machine so
        // `HandshakeBehavior.inboundMessage` can read it in the same pass.
        if case .refuse(let reason) = m {
            state.lastHandshakeRefusal = reason
        }
        do {
            state.handshake = try state.handshake.afterReceive(m)
            state.handshakeSentAt = nil
            if case .acceptVersion(let v, let vd) = m {
                state.negotiatedVersion = NegotiatedVersion(version: v, versionData: vd)
            }
        } catch {
            state.violation = true
        }
    }

    private func applyInboundKeepAlive(_ m: KeepAliveMessage, state: inout PeerState) {
        do {
            state.keepAlive = try state.keepAlive.afterReceive(m)
            if case .keepAliveResponse(let cookie) = m {
                if let inFlight = state.keepAliveCookieInFlight {
                    if cookie != inFlight {
                        state.violation = true
                    } else {
                        state.keepAliveCookieInFlight = nil
                        state.keepAliveSentAt = nil
                        // Good service clears the record of earlier failures.
                        state.hasAnsweredKeepAlive = true
                        state.errorCount = 0
                        state.failureCount = 0
                    }
                }
            }
        } catch {
            state.violation = true
        }
    }

    private func applyInboundPeerSharing(_ m: PeerSharingMessage, state: inout PeerState) {
        switch m {
        case .shareRequest(let amount):
            // Responder side: the remote is asking us. Stash the amount; do
            // NOT advance our local (initiator) state machine. The peer may
            // only ask if we offered it, and must wait for each reply.
            guard handshakeBehavior.config.offersPeerSharing,
                  state.isInitialized,
                  !state.peerEndedSharing,
                  state.shareReplyDue == nil else {
                state.violation = true
                return
            }
            state.shareReplyDue = amount
            state.inboundPeerSharingRequest = amount
        case .sharePeers(let peers):
            do {
                state.peerSharing = try state.peerSharing.afterReceive(m)
                let requested = state.peerSharingRequested
                state.peerSharingRequested = nil
                state.peerSharingSentAt = nil
                guard let requested, peers.count <= Int(requested) else {
                    state.violation = true
                    return
                }
                state.peerSharingResponse = peers
            } catch {
                state.violation = true
            }
        case .done:
            // Only the side that asks may end the protocol, so this is about
            // the peer's requests. It may end them once, and not while a reply
            // is due.
            guard handshakeBehavior.config.offersPeerSharing,
                  state.isInitialized,
                  !state.peerEndedSharing,
                  state.shareReplyDue == nil else {
                state.violation = true
                return
            }
            state.peerEndedSharing = true
        }
    }

    // MARK: - Apply layer (outbound)

    /// Advance the appropriate state machine for an outbound message. Returns
    /// `false` if the message is not legal now; it must then not be sent. That
    /// is a fault on our side and never counts against the peer.
    private func applyOutbound(_ pid: PeerID, _ message: AnyMiniProtocolMessage) -> Bool {
        guard var state = peers[pid], state.isServed else { return false }

        do {
            switch message {
            case .handshake(let m):
                state.handshake = try state.handshake.afterSend(m)
                state.handshakeSentAt = now()

            case .keepAlive(let m):
                state.keepAlive = try state.keepAlive.afterSend(m)
                if case .keepAlive = m { state.keepAliveSentAt = now() }

            case .peerSharing(let m):
                switch m {
                case .sharePeers:
                    // Responder reply — we're answering a remote request, so
                    // we do NOT advance our own initiator state machine. The
                    // peer may send its next request now.
                    state.shareReplyDue = nil
                case .shareRequest(let amount):
                    state.peerSharing = try state.peerSharing.afterSend(m)
                    state.peerSharingRequested = amount
                    state.peerSharingSentAt = now()
                case .done:
                    state.peerSharing = try state.peerSharing.afterSend(m)
                }

            case .chainSync(let m):
                state.chainSync = try state.chainSync.afterSend(m)

            case .blockFetch(let m):
                state.blockFetch = try state.blockFetch.afterSend(m)

            case .txSubmission2(let m):
                state.txSubmission = try state.txSubmission.afterSend(m)
            }
        } catch {
            logger.error(
                "dropping an outbound message that is not legal now",
                metadata: ["peer": "\(pid)", "error": "\(error)"]
            )
            return false
        }

        peers[pid] = state
        return true
    }

    // MARK: - Outbound flush

    /// Settle everything the visitors queued, then give the resulting commands
    /// to the interface.
    private func flushOutbound() async {
        settleOutbound()
        for pid in Array(commandQueues.keys) {
            await deliverCommands(to: pid)
        }
    }

    /// Apply every queued item to the peers' state, yield the events, and move
    /// the commands to the queue of their peer. Does not suspend, so a later
    /// pass sees, for example, that a request is already outstanding.
    private func settleOutbound() {
        // Visitors may queue more items in `outboundMessage`.
        while !outboundQueue.isEmpty {
            for item in outboundQueue.drain() {
                switch item {
                case .event(let event):
                    eventsContinuation.yield(event)
                case .command(let command):
                    settle(command)
                }
            }
        }
    }

    private func settle(_ command: InterfaceCommand) {
        let pid: PeerID
        switch command {
        case .connect(let peer):
            pid = peer
            lastConnectionID += 1
            peers[pid]?.connectionID = lastConnectionID

        case .send(let peer, let message):
            pid = peer
            guard applyOutbound(pid, message) else { return }
            runVisitorsForPeer(pid) { v, s, q in v.outboundMessage(pid, &s, &q) }

        case .disconnect(let peer):
            pid = peer
            switch peers[pid]?.connection {
            case .connecting, .connected, .initialized, .errored:
                peers[pid]?.awaitingClose = true
            case .new, .disconnected, nil:
                break
            }
        }
        commandQueues[pid, default: []].append(
            QueuedCommand(command: command, connectionID: peers[pid]?.connectionID ?? 0)
        )
    }

    /// Give a peer's commands to the interface, in order. Only one call does
    /// this at a time; others leave their commands to it.
    private func deliverCommands(to pid: PeerID) async {
        guard delivering.insert(pid).inserted else { return }
        defer { delivering.remove(pid) }

        while var queue = commandQueues[pid], !queue.isEmpty {
            let next = queue.removeFirst()
            commandQueues[pid] = queue.isEmpty ? nil : queue

            // The state may have changed while the command waited.
            let state = peers[pid]
            let isCurrent = state?.connectionID == next.connectionID
            switch next.command {
            case .send:
                guard isCurrent, state?.isServed == true else { continue }
            case .connect:
                guard isCurrent, state?.awaitingClose == false else {
                    // Excluded, demoted or banned before the dial started. The
                    // interface will not report an end for it, so do it here.
                    handleDisconnected(pid)
                    settleOutbound()
                    continue
                }
            case .disconnect:
                break
            }
            await interface.dispatch(next.command)
        }
    }
}
