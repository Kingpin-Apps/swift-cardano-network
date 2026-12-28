import Foundation
import NIOCore
import SwiftCardanoCore

// MARK: - LedgerPeerRelay

/// A network relay of a ledger peer that has an address and a port.
///
/// Wire: list[3]: [uint(kind), uint(port), address]
///   kind 0 — DNS hostname: address = bytes(hostname_utf8)
///   kind 1 — IPv4 address: address = list of 4 octets
///   kind 2 — IPv6 address: address = list of 16 octets
///
/// The fourth kind, an SRV record, has no port. ``LedgerPeer/srvRelays`` has those.
public struct LedgerPeerRelay: Sendable {
    /// How the relay gives its address.
    public enum Kind: Sendable, Equatable, Hashable {
        case dns, ipv4, ipv6
    }

    /// Human-readable address — a DNS hostname (e.g. "relay.example.com"), a
    /// dot-notation IPv4 address (e.g. "73.54.73.48") or an IPv6 address
    /// (e.g. "2001:db8:0:0:0:0:0:1").
    public let address: String
    /// TCP port for this relay.
    public let port: UInt16
    /// How the relay gives its address.
    public let kind: Kind

    /// Creates a relay. The kind is read from the form of `address`.
    public init(address: String, port: UInt16) {
        let kind: Kind
        switch try? SocketAddress(ipAddress: address, port: Int(port)) {
        case .v4: kind = .ipv4
        case .v6: kind = .ipv6
        default:  kind = .dns
        }
        self.init(address: address, port: port, kind: kind)
    }

    init(address: String, port: UInt16, kind: Kind) {
        self.address = address
        self.port = port
        self.kind = kind
    }
}

extension LedgerPeerRelay: Equatable {}
extension LedgerPeerRelay: Hashable {}

// MARK: - LedgerPeer

/// A single ledger peer entry with its stake weights and relay addresses.
///
/// Wire: list[2]:
///   [0] AccumulatedRelativeStake: list[2]: [num: uint, den: uint]
///   [1] list[2]:
///       [0] PoolStake (RelativeStake): list[2]: [num: uint, den: uint]
///       [1] indefiniteList of LedgerPeerRelay
///
/// The `accumulatedRelativeStake` is the cumulative fraction up to and including this pool.
/// The `relativeStake` is this pool's individual contribution.
public struct LedgerPeer: Sendable {
    /// Cumulative relative stake up to and including this pool.
    public let accumulatedRelativeStake: UnitInterval
        /// This pool's individual relative stake.
    public let relativeStake: UnitInterval
    /// Network relay addresses for this pool.
    public let relays: [LedgerPeerRelay]
    /// Domain names of this pool's SRV relays. The SRV record gives the port.
    public let srvRelays: [String]
    /// Relays of a kind this library does not know, as the node sent them.
    public let unknownRelays: [Primitive]

    public init(
        accumulatedRelativeStake: UnitInterval,
        relativeStake: UnitInterval,
        relays: [LedgerPeerRelay],
        srvRelays: [String] = [],
        unknownRelays: [Primitive] = []
    ) {
        self.accumulatedRelativeStake = accumulatedRelativeStake
        self.relativeStake = relativeStake
        self.relays = relays
        self.srvRelays = srvRelays
        self.unknownRelays = unknownRelays
    }
}

extension LedgerPeer: Equatable {}
extension LedgerPeer: Hashable {}

// MARK: - BigLedgerPeerSnapshot

/// A snapshot of big ledger peers for bootstrapping peer selection.
///
/// Returned by `GetBigLedgerPeerSnapshot` (query tag 34).
///
/// Big ledger peers are pools whose combined stake exceeds approximately 50% of total
/// active stake. New nodes use this snapshot for initial peer discovery before they
/// have synced enough chain state to perform full peer selection.
///
/// Wire format (snapshot version 1 — pre-NtCv23 nodes):
///   list[2]:
///     [0] uint(1)       — snapshot encoding version
///     [1] list[2]:
///         [0] WithOrigin(SlotNo):
///                 Origin:  list[1]: [uint(0)]
///                 At(s):   list[2]: [uint(1), uint(s)]
///         [1] indefiniteList of v1-shaped peers
///                 list[2]: [accStake list[2], list[2]: [poolStake list[2], relays]]
///
/// Wire format (snapshot version 2 — cardano-node 10.7.0+, NtCv23 SRV form):
///   list[2]:
///     [0] uint(2)       — snapshot encoding version
///     [1] list[3]:
///         [0] Tip — list[3]: [uint(1), slot:uint, hash:bytes(32)]
///                   (or list[1]: [uint(0)] for genesis/origin — not yet observed
///                   in the wild; treated symmetrically with the WithOrigin path)
///         [1] uint — peer count (advisory; we count peers by length anyway)
///         [2] indefiniteList of v2-shaped peers
///                 list[3]: [accStake list[2], poolStake list[2], relays]
public struct BigLedgerPeerSnapshot: Serializable {
    /// Slot when the snapshot was taken (nil = genesis/origin).
    public let snapshotSlot: UInt64?
    /// Block-hash anchor when the snapshot was taken.  Always nil for v1
    /// snapshots; populated for v2 (NtCv23+) snapshots.
    public let snapshotHash: Data?
    /// Ledger peers, sorted by ascending accumulated relative stake.
    public let peers: [LedgerPeer]

    public init(snapshotSlot: UInt64?, snapshotHash: Data? = nil, peers: [LedgerPeer]) {
        self.snapshotSlot = snapshotSlot
        self.snapshotHash = snapshotHash
        self.peers = peers
    }

    public init(from primitive: Primitive) throws {
        guard case .list(let top) = primitive, top.count >= 2 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected list[2+], got \(primitive)")
        }
        let snapshotVersion: UInt64
        switch top[0] {
        case .uint(let u): snapshotVersion = u
        case .int(let i) where i >= 0: snapshotVersion = UInt64(i)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected uint snapshot version, got \(top[0])")
        }
        guard case .list(let inner) = top[1] else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected list inner content, got \(top[1])")
        }
        switch snapshotVersion {
        case 1:
            guard inner.count >= 2 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v1: expected inner list[2+], got count \(inner.count)")
            }
            snapshotSlot = try Self.decodeWithOriginSlot(inner[0])
            snapshotHash = nil
            peers = try Self.decodePeers(inner[1], shape: .v1)
        case 2:
            guard inner.count >= 3 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v2: expected inner list[3+], got count \(inner.count)")
            }
            let (slot, hash) = try Self.decodeTip(inner[0])
            snapshotSlot = slot
            snapshotHash = hash
            // inner[1] is an advisory peer count we ignore.
            peers = try Self.decodePeers(inner[2], shape: .v2)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: unknown snapshot version \(snapshotVersion)")
        }
    }

    public func toPrimitive() throws -> Primitive {
        // Always emit v1 — this library doesn't currently produce snapshots for
        // node-side use.  Decoding is what matters.
        let slotPrim = Self.encodeWithOriginSlot(snapshotSlot)
        let peersPrim = Primitive.indefiniteList(IndefiniteList(try peers.map { try Self.encodePeer($0) }))
        return .list([.uint(1), .list([slotPrim, peersPrim])])
    }

    // MARK: - Tip (v2 anchor)

    private static func decodeTip(_ p: Primitive) throws -> (slot: UInt64?, hash: Data?) {
        guard case .list(let items) = p, !items.isEmpty else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot v2: expected Tip list, got \(p)")
        }
        switch items[0] {
        case .uint(0), .int(0):
            return (nil, nil)  // Origin
        case .uint(1), .int(1):
            guard items.count >= 3 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v2: Tip At missing slot or hash (count=\(items.count))")
            }
            let slot: UInt64
            switch items[1] {
            case .uint(let u): slot = UInt64(u)
            case .int(let i) where i >= 0: slot = UInt64(i)
            default:
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v2: expected uint slot, got \(items[1])")
            }
            guard case .bytes(let h) = items[2] else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v2: expected bytes hash, got \(items[2])")
            }
            return (slot, h)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot v2: unexpected Tip tag \(items[0])")
        }
    }

    // MARK: - WithOrigin(SlotNo)

    private static func decodeWithOriginSlot(_ p: Primitive) throws -> UInt64? {
        guard case .list(let items) = p, !items.isEmpty else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected WithOrigin list for slot, got \(p)")
        }
        switch items[0] {
        case .uint(0), .int(0):
            return nil  // Origin
        case .uint(1), .int(1):
            guard items.count >= 2 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot: WithOrigin At missing slot value")
            }
            switch items[1] {
            case .uint(let u): return UInt64(u)
            case .int(let i) where i >= 0: return UInt64(i)
            default:
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot: expected uint slot value, got \(items[1])")
            }
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: unexpected WithOrigin tag \(items[0])")
        }
    }

    private static func encodeWithOriginSlot(_ slot: UInt64?) -> Primitive {
        guard let slot else { return .list([.uint(0)]) }
        return .list([.uint(1), .uint(UInt64(slot))])
    }

    // MARK: - Peers

    private enum PeerShape { case v1, v2 }

    private static func decodePeers(_ p: Primitive, shape: PeerShape) throws -> [LedgerPeer] {
        let items: [Primitive]
        switch p {
        case .list(let l): items = l
        case .indefiniteList(let l): items = Array(l)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected list for peers, got \(p)")
        }
        return try items.map { try decodePeer($0, shape: shape) }
    }

    private static func decodePeer(_ p: Primitive, shape: PeerShape) throws -> LedgerPeer {
        guard case .list(let f) = p else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected list for peer, got \(p)")
        }
        switch shape {
        case .v1:
            // list[2]: [accumulatedRelativeStake, list[2]: [relativeStake, relays]]
            guard f.count >= 2 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v1: expected list[2+] for peer, got count \(f.count)")
            }
            let accStake = try decodeRational(f[0], label: "accumulatedRelativeStake")
            guard case .list(let inner) = f[1], inner.count >= 2 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v1: expected inner list[2+], got \(f[1])")
            }
            let poolStake = try decodeRational(inner[0], label: "relativeStake")
            return try decodeRelays(inner[1], accumulated: accStake, relative: poolStake)
        case .v2:
            // list[3]: [accumulatedRelativeStake, relativeStake, relays] — flattened
            guard f.count >= 3 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot v2: expected list[3+] for peer, got count \(f.count)")
            }
            let accStake = try decodeRational(f[0], label: "accumulatedRelativeStake")
            let poolStake = try decodeRational(f[1], label: "relativeStake")
            return try decodeRelays(f[2], accumulated: accStake, relative: poolStake)
        }
    }

    private static func decodeRational(_ p: Primitive, label: String) throws -> UnitInterval {
        try LedgerCBOR.unitInterval(p, "BigLedgerPeerSnapshot \(label)")
    }

    /// Decodes a peer's relays.
    ///
    ///   [0, port, bytes]        — DNS hostname
    ///   [1, port, [4 octets]]   — IPv4 address
    ///   [2, port, [16 octets]]  — IPv6 address
    ///   [3, bytes]              — SRV domain, without a port
    ///
    /// A pool operator chooses its relays, so a kind that is not known must not
    /// hide the other relays and pools. It is kept as it was sent.
    private static func decodeRelays(
        _ p: Primitive, accumulated: UnitInterval, relative: UnitInterval
    ) throws -> LedgerPeer {
        var relays: [LedgerPeerRelay] = []
        var srvRelays: [String] = []
        var unknownRelays: [Primitive] = []
        for item in try LedgerCBOR.elements(p, "BigLedgerPeerSnapshot relays") {
            guard let fields = item.arrayElements, let first = fields.first else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "BigLedgerPeerSnapshot: expected a relay list, got \(item)")
            }
            switch try LedgerCBOR.uint(first, "BigLedgerPeerSnapshot relay kind") {
            case 0:
                let (port, address) = try portAndAddress(fields)
                relays.append(LedgerPeerRelay(address: try domain(address), port: port, kind: .dns))
            case 1:
                let (port, address) = try portAndAddress(fields)
                let host = try octets(address, count: 4).map { String($0) }.joined(separator: ".")
                relays.append(LedgerPeerRelay(address: host, port: port, kind: .ipv4))
            case 2:
                let (port, address) = try portAndAddress(fields)
                let bytes = try octets(address, count: 16)
                let host = stride(from: 0, to: 16, by: 2)
                    .map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
                    .joined(separator: ":")
                relays.append(LedgerPeerRelay(address: host, port: port, kind: .ipv6))
            case 3:
                guard fields.count == 2 else {
                    throw LedgerStateDecodingError.unexpectedFormat(
                        "BigLedgerPeerSnapshot: expected [3, domain] for an SRV relay, got \(item)")
                }
                srvRelays.append(try domain(fields[1]))
            default:
                unknownRelays.append(item)
            }
        }
        return LedgerPeer(
            accumulatedRelativeStake: accumulated, relativeStake: relative,
            relays: relays, srvRelays: srvRelays, unknownRelays: unknownRelays)
    }

    private static func portAndAddress(_ fields: [Primitive]) throws -> (UInt16, Primitive) {
        guard fields.count >= 3, let port = portValue(fields[1]) else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected [kind, port, address] for a relay, got \(fields)")
        }
        return (port, fields[2])
    }

    /// A domain name, sent as bytes (ASCII/UTF-8).
    private static func domain(_ p: Primitive) throws -> String {
        switch p {
        case .string(let name): return name
        case .bytes(let bytes):
            if let name = String(bytes: bytes, encoding: .utf8) { return name }
        default: break
        }
        throw LedgerStateDecodingError.unexpectedFormat(
            "BigLedgerPeerSnapshot: expected a domain name, got \(p)")
    }

    /// An IP address, sent as a list of octets.
    private static func octets(_ p: Primitive, count: Int) throws -> [UInt8] {
        let octets: [UInt8]
        if case .bytes(let bytes) = p {
            octets = Array(bytes)
        } else {
            octets = try LedgerCBOR.elements(p, "BigLedgerPeerSnapshot IP address").map {
                guard let octet = UInt8(exactly: try LedgerCBOR.uint($0, "BigLedgerPeerSnapshot octet")) else {
                    throw LedgerStateDecodingError.unexpectedFormat(
                        "BigLedgerPeerSnapshot: \($0) is not an octet")
                }
                return octet
            }
        }
        guard octets.count == count else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: expected \(count) octets, got \(octets.count)")
        }
        return octets
    }

    private static func portValue(_ p: Primitive) -> UInt16? {
        switch p {
        case .uint(let u) where u <= UInt(UInt16.max): return UInt16(u)
        case .int(let i) where i >= 0 && i <= Int(UInt16.max): return UInt16(i)
        default: return nil
        }
    }

    private static func encodePeer(_ peer: LedgerPeer) throws -> Primitive {
        let accNum = UInt64(peer.accumulatedRelativeStake.numerator)
        let accDen = UInt64(peer.accumulatedRelativeStake.denominator)
        let poolNum = UInt64(peer.relativeStake.numerator)
        let poolDen = UInt64(peer.relativeStake.denominator)
        var relays = try peer.relays.map { try encodeRelay($0) }
        relays += peer.srvRelays.map { .list([.uint(3), .bytes(Data($0.utf8))]) }
        relays += peer.unknownRelays
        let relaysPrim = Primitive.indefiniteList(IndefiniteList(relays))
        return .list([
            .list([.uint(accNum), .uint(accDen)]),
            .list([.list([.uint(poolNum), .uint(poolDen)]), relaysPrim]),
        ])
    }

    private static func encodeRelay(_ relay: LedgerPeerRelay) throws -> Primitive {
        let kind: UInt64
        let octets: [UInt8]
        switch (relay.kind, try? SocketAddress(ipAddress: relay.address, port: Int(relay.port))) {
        case (.dns, _):
            return .list([.uint(0), .uint(UInt64(relay.port)), .bytes(Data(relay.address.utf8))])
        case (.ipv4, .v4(let address)?):
            kind = 1
            octets = withUnsafeBytes(of: address.address.sin_addr) { Array($0) }
        case (.ipv6, .v6(let address)?):
            kind = 2
            octets = withUnsafeBytes(of: address.address.sin6_addr) { Array($0) }
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "BigLedgerPeerSnapshot: \(relay.address) is not an address of kind \(relay.kind)")
        }
        return .list([
            .uint(kind), .uint(UInt64(relay.port)),
            .indefiniteList(IndefiniteList(octets.map { .uint(UInt64($0)) })),
        ])
    }

    public static func == (lhs: BigLedgerPeerSnapshot, rhs: BigLedgerPeerSnapshot) -> Bool {
        lhs.snapshotSlot == rhs.snapshotSlot && lhs.peers == rhs.peers
    }

    public func hash(into hasher: inout Hasher) {
        snapshotSlot.hash(into: &hasher)
        peers.hash(into: &hasher)
    }
}
