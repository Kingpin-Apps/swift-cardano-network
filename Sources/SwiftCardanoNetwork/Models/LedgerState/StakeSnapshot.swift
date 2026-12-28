import Foundation
import OrderedCollections
import SwiftCardanoCore

// MARK: - SnapshotStakeEntry

/// A single stake entry: stake credential → lovelace.
public struct SnapshotStakeEntry: Serializable {
    public let credential: StakeCredential
    public let lovelace: UInt64

    public init(credential: StakeCredential, lovelace: UInt64) {
        self.credential = credential
        self.lovelace = lovelace
    }

    public init(from primitive: Primitive) throws {
        guard case .list(let f) = primitive, f.count >= 2 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "SnapshotStakeEntry: expected [credential, lovelace]")
        }
        credential = try StakeCredential(from: f[0])
        switch f[1] {
        case .uint(let u):              lovelace = UInt64(u)
        case .int(let i) where i >= 0:  lovelace = UInt64(i)
        default:
            throw LedgerStateDecodingError.unexpectedFormat("SnapshotStakeEntry: expected uint lovelace")
        }
    }

    public func toPrimitive() throws -> Primitive {
        .list([try credential.toPrimitive(), .uint(UInt64(lovelace))])
    }

    public func toDict() throws -> Primitive {
        var dict = OrderedDictionary<Primitive, Primitive>()
        dict[.string("credential")] = try credential.toPrimitive()
        dict[.string("lovelace")]   = .uint(UInt64(lovelace))
        return .orderedDict(dict)
    }

    public static func == (lhs: SnapshotStakeEntry, rhs: SnapshotStakeEntry) -> Bool {
        (try? lhs.credential.toPrimitive()) == (try? rhs.credential.toPrimitive())
            && lhs.lovelace == rhs.lovelace
    }

    public func hash(into hasher: inout Hasher) {
        if let p = try? credential.toPrimitive() { p.hash(into: &hasher) }
        lovelace.hash(into: &hasher)
    }
}

// MARK: - SnapshotDelegationEntry

/// A single delegation entry: stake credential → pool operator.
public struct SnapshotDelegationEntry: Serializable {
    public let credential: StakeCredential
    /// Stake-pool operator (bech32 `pool…` ID; underlying 28-byte key hash).
    public let poolOperator: PoolOperator

    public init(credential: StakeCredential, poolOperator: PoolOperator) {
        self.credential = credential
        self.poolOperator = poolOperator
    }

    public init(from primitive: Primitive) throws {
        guard case .list(let f) = primitive, f.count >= 2 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "SnapshotDelegationEntry: expected [credential, poolOperator]")
        }
        credential   = try StakeCredential(from: f[0])
        poolOperator = try PoolOperator(from: f[1])
    }

    public func toPrimitive() throws -> Primitive {
        .list([try credential.toPrimitive(), try poolOperator.toPrimitive()])
    }

    public func toDict() throws -> Primitive {
        var dict = OrderedDictionary<Primitive, Primitive>()
        dict[.string("credential")]   = try credential.toPrimitive()
        dict[.string("poolOperator")] = try poolOperator.toDict()
        return .orderedDict(dict)
    }

    public static func == (lhs: SnapshotDelegationEntry, rhs: SnapshotDelegationEntry) -> Bool {
        (try? lhs.credential.toPrimitive()) == (try? rhs.credential.toPrimitive())
            && lhs.poolOperator == rhs.poolOperator
    }

    public func hash(into hasher: inout Hasher) {
        if let p = try? credential.toPrimitive() { p.hash(into: &hasher) }
        poolOperator.hash(into: &hasher)
    }
}

// MARK: - SnapshotPoolParamEntry

/// A single pool parameter entry: pool operator → PoolParams.
public struct SnapshotPoolParamEntry: Serializable {
    /// Stake-pool operator (bech32 `pool…` ID; underlying 28-byte key hash).
    public let poolOperator: PoolOperator
    /// Registered pool parameters at this snapshot boundary.
    public let params: PoolParams

    public init(poolOperator: PoolOperator, params: PoolParams) {
        self.poolOperator = poolOperator
        self.params = params
    }

    public init(from primitive: Primitive) throws {
        guard case .list(let f) = primitive, f.count >= 2 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "SnapshotPoolParamEntry: expected [poolOperator, params]")
        }
        poolOperator = try PoolOperator(from: f[0])
        params       = try PoolParams(from: f[1])
    }

    public func toPrimitive() throws -> Primitive {
        .list([try poolOperator.toPrimitive(), try params.toPrimitive()])
    }

    public func toDict() throws -> Primitive {
        var dict = OrderedDictionary<Primitive, Primitive>()
        dict[.string("poolOperator")] = try poolOperator.toDict()
        dict[.string("params")]       = try params.toPrimitive()
        return .orderedDict(dict)
    }

    public static func == (lhs: SnapshotPoolParamEntry, rhs: SnapshotPoolParamEntry) -> Bool {
        lhs.poolOperator == rhs.poolOperator
            && (try? lhs.params.toPrimitive()) == (try? rhs.params.toPrimitive())
    }

    public func hash(into hasher: inout Hasher) {
        poolOperator.hash(into: &hasher)
    }
}

// MARK: - StakeSnapshot

/// One stake snapshot (mark, set, or go) taken at an epoch boundary.
///
/// Wire format: a 3-element CBOR list:
/// ```
/// [stakeVMap, delegationsVMap, poolParamsVMap]
/// ```
/// All three are sorted CBOR dicts (VMap) with credential/key-hash keys:
/// - `stakeVMap`:       `{ StakeCredential → Lovelace }` — active stake per credential.
/// - `delegationsVMap`: `{ StakeCredential → bytes(28) }` — pool key hash per delegator.
/// - `poolParamsVMap`:  `{ bytes(28) → PoolParams }` — registered pool parameters.
///
/// Newer ledger versions join the first two maps and send a 2-element list:
/// ```
/// [activeStakeVMap, poolSnapshotsVMap]
/// ```
/// - `activeStakeVMap`:   `{ StakeCredential → [Lovelace, bytes(28)] }` — read into
///   ``stake`` and ``delegations``.
/// - `poolSnapshotsVMap`: `{ bytes(28) → pool snapshot }` — kept in ``poolSnapshots``.
///
/// Since cardano-ledger-core 1.22 (cardano-node 11.2) each snapshot is inside one more
/// list, with values that only Leios uses after it:
/// ```
/// mark: [snapshot, epochNo, leiosCommitteeSize, leiosMaxKeyAge?]
/// set:  [snapshot, leiosCommittee]
/// go:   [snapshot]
/// ```
/// The snapshot is read from there. The values after it are not kept, and the snapshot
/// is written without that list.
public struct StakeSnapshot: Serializable {

    /// Stake distribution at this snapshot: credential → lovelace.
    public let stake: [SnapshotStakeEntry]

    /// Delegation map at this snapshot: credential → pool key hash.
    public let delegations: [SnapshotDelegationEntry]

    /// Pool parameters at this snapshot: pool key hash → PoolParams.
    ///
    /// Empty when the node sent the newer form, which has ``poolSnapshots`` instead.
    public let poolParams: [SnapshotPoolParamEntry]

    /// The per-pool records of the newer form, as the node sent them. They do not hold
    /// complete `PoolParams`. Empty when the node sent ``poolParams``.
    public let poolSnapshots: [PoolOperator: Primitive]

    public init(
        stake: [SnapshotStakeEntry] = [],
        delegations: [SnapshotDelegationEntry] = [],
        poolParams: [SnapshotPoolParamEntry] = [],
        poolSnapshots: [PoolOperator: Primitive] = [:]
    ) {
        self.stake       = stake
        self.delegations = delegations
        self.poolParams  = poolParams
        self.poolSnapshots = poolSnapshots
    }

    public init(from primitive: Primitive) throws {
        guard case .list(var f) = primitive else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "StakeSnapshot: expected list, got \(primitive)")
        }
        // A snapshot starts with a map, so a list there is a snapshot inside a list.
        if case .list(let snapshot)? = f.first { f = snapshot }
        switch f.count {
        case 3:
            stake         = try Self.parseStakeMap(f[0])
            delegations   = try Self.parseDelegationsMap(f[1])
            poolParams    = try Self.parsePoolParamsMap(f[2])
            poolSnapshots = [:]
        case 2:
            let active = try Self.mapPairs(f[0], label: "activeStakeVMap").map { (key, value) in
                guard case .list(let entry) = value, entry.count == 2 else {
                    throw LedgerStateDecodingError.unexpectedFormat(
                        "StakeSnapshot: active stake must be [lovelace, pool], got \(value)")
                }
                return (
                    credential: try StakeCredential(from: key),
                    lovelace: try Self.uint(entry[0], label: "stake lovelace"),
                    pool: try PoolOperator(from: entry[1])
                )
            }
            stake       = active.map { SnapshotStakeEntry(credential: $0.credential, lovelace: $0.lovelace) }
            delegations = active.map { SnapshotDelegationEntry(credential: $0.credential, poolOperator: $0.pool) }
            poolParams  = []
            var records: [PoolOperator: Primitive] = [:]
            for (key, value) in try Self.mapPairs(f[1], label: "poolSnapshotsVMap") {
                guard case .list = value else {
                    throw LedgerStateDecodingError.unexpectedFormat(
                        "StakeSnapshot: a pool snapshot must be a list, got \(value)")
                }
                records[try PoolOperator(from: key)] = value
            }
            poolSnapshots = records
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "StakeSnapshot: expected [stake, delegations, poolParams] or [activeStake, poolSnapshots], got \(f.count) elements")
        }
    }

    /// The pool distribution of this snapshot, by the ledger's `calculatePoolDistr`.
    ///
    /// Pools without delegators are not part of it.
    ///
    /// - Throws: `LedgerStateDecodingError` when the snapshot has the older form, which
    ///   does not hold the stake of each pool.
    func poolDistribution() throws -> PoolDistr {
        guard poolParams.isEmpty else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "StakeSnapshot: no stake per pool to make the pool distribution from")
        }
        var total: UInt64 = 0
        for entry in stake {
            let sum = total.addingReportingOverflow(entry.lovelace)
            guard !sum.overflow else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "StakeSnapshot: the total stake is out of range")
            }
            total = sum.partialValue
        }
        var entries: [PoolDistrEntry] = []
        for (pool, value) in poolSnapshots {
            // [stake, ratio, owners, ownersStake, vrf, (blsKey,) pledge, cost, margin,
            //  numDelegators, account]
            guard case .list(let record) = value, record.count == 10 || record.count == 11 else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "StakeSnapshot: unknown form of a pool snapshot: \(value)")
            }
            let delegators = try LedgerCBOR.uint(
                record[record.count - 2], "StakeSnapshot numDelegators")
            guard delegators > 0 else { continue }
            let ratio = try LedgerCBOR.fraction(record[1], "StakeSnapshot stake ratio")
            entries.append(
                PoolDistrEntry(
                    poolOperator: pool,
                    stakeNumerator: ratio.numerator,
                    stakeDenominator: ratio.denominator,
                    vrfKeyHash: try VrfKeyHash(from: record[4]),
                    absoluteStake: try LedgerCBOR.uint(record[0], "StakeSnapshot pool stake")))
        }
        // The ledger's order, so that equal states compare equal.
        entries.sort {
            $0.poolOperator.poolKeyHash.payload.lexicographicallyPrecedes(
                $1.poolOperator.poolKeyHash.payload)
        }
        // The ledger uses 1 for no stake, because it divides by the total.
        return PoolDistr(entries: entries, totalStake: max(total, 1))
    }

    public func toPrimitive() throws -> Primitive {
        if !poolSnapshots.isEmpty { return try activeStakePrimitive() }
        var stakePairs: [(Primitive, Primitive)] = []
        for entry in stake {
            stakePairs.append((try entry.credential.toPrimitive(), .uint(UInt64(entry.lovelace))))
        }
        var delegPairs: [(Primitive, Primitive)] = []
        for entry in delegations {
            delegPairs.append((try entry.credential.toPrimitive(), try entry.poolOperator.toPrimitive()))
        }
        var poolPairs: [(Primitive, Primitive)] = []
        for entry in poolParams {
            poolPairs.append((try entry.poolOperator.toPrimitive(), try entry.params.toPrimitive()))
        }
        return .list([
            .frozenDict(try LedgerCBOR.dictionary(stakePairs)),
            .frozenDict(try LedgerCBOR.dictionary(delegPairs)),
            .frozenDict(try LedgerCBOR.dictionary(poolPairs)),
        ])
    }

    /// The newer 2-element form, which has room for ``poolSnapshots``.
    private func activeStakePrimitive() throws -> Primitive {
        var pools: [Primitive: Primitive] = [:]
        for entry in delegations {
            pools[try entry.credential.toPrimitive()] = try entry.poolOperator.toPrimitive()
        }
        var active: [(Primitive, Primitive)] = []
        for entry in stake {
            let key = try entry.credential.toPrimitive()
            guard let pool = pools[key] else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "StakeSnapshot: stake without a delegation cannot be written with poolSnapshots")
            }
            active.append((key, .list([.uint(entry.lovelace), pool])))
        }
        var records: [(Primitive, Primitive)] = []
        for (pool, record) in poolSnapshots {
            records.append((try pool.toPrimitive(), record))
        }
        return .list([
            .frozenDict(try LedgerCBOR.dictionary(active)),
            .frozenDict(try LedgerCBOR.dictionary(records)),
        ])
    }

    // MARK: - Private helpers

    private static func parseStakeMap(_ primitive: Primitive) throws -> [SnapshotStakeEntry] {
        try mapPairs(primitive, label: "stakeVMap").map { (key, value) in
            SnapshotStakeEntry(
                credential: try StakeCredential(from: key),
                lovelace: try uint(value, label: "stake lovelace")
            )
        }
    }

    private static func parseDelegationsMap(
        _ primitive: Primitive
    ) throws -> [SnapshotDelegationEntry] {
        try mapPairs(primitive, label: "delegationsVMap").map { (key, value) in
            SnapshotDelegationEntry(
                credential: try StakeCredential(from: key),
                poolOperator: try PoolOperator(from: value)
            )
        }
    }

    private static func parsePoolParamsMap(
        _ primitive: Primitive
    ) throws -> [SnapshotPoolParamEntry] {
        try mapPairs(primitive, label: "poolParamsVMap").map { (key, value) in
            SnapshotPoolParamEntry(
                poolOperator: try PoolOperator(from: key),
                params: try PoolParams(from: value)
            )
        }
    }

    private static func mapPairs(
        _ primitive: Primitive,
        label: String
    ) throws -> [(Primitive, Primitive)] {
        switch primitive {
        case .dict(let d):        return Array(d)
        case .orderedDict(let d): return d.map { ($0.key, $0.value) }
        case .frozenDict(let d):  return Array(d)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "StakeSnapshot: expected map for \(label)")
        }
    }

    private static func uint(_ p: Primitive, label: String) throws -> UInt64 {
        switch p {
        case .uint(let v): return UInt64(v)
        case .int(let v) where v >= 0: return UInt64(v)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "StakeSnapshot: expected uint for \(label)")
        }
    }

}

extension StakeSnapshot: Equatable {
    public static func == (lhs: StakeSnapshot, rhs: StakeSnapshot) -> Bool {
        lhs.stake == rhs.stake
            && lhs.delegations == rhs.delegations
            && lhs.poolParams == rhs.poolParams
            && lhs.poolSnapshots == rhs.poolSnapshots
    }
}

extension StakeSnapshot: Hashable {
    public func hash(into hasher: inout Hasher) {
        stake.count.hash(into: &hasher)
    }
}
