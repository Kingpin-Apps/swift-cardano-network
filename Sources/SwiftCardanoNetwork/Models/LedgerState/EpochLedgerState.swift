import Foundation
import SwiftCardanoCore

/// Partial decode of the Conway `LedgerState`, contained in `CurrentEpochState`.
///
/// Wire format: a CBOR array `[certState, utxoState]`. Newer ledger versions add
/// a third element, which is not read.
/// `utxoState` is itself a 5- or 6-element array:
/// ```
/// [ utxo, deposited, fees, govState, stakeDistr, donation? ]
/// ```
///
/// The UTxO map is kept opaque due to its size and era-dependent internal structure.
/// Use the targeted LSQ queries (`queryUTxO`, etc.) when you need specific UTxO data.
public struct EpochLedgerState: Serializable {

    // MARK: - UTxO state scalars

    /// Total Lovelace locked in protocol deposits.
    public let deposited: UInt64

    /// Fees accumulated in the UTxO state for the current epoch.
    public let fees: UInt64

    /// Treasury donation amount (Conway era; zero if not present).
    public let donation: UInt64

    // MARK: - Typed sub-structures

    /// Conway governance state (proposals, committee, constitution, protocol params, DRep state).
    /// `nil` when the value is not a Conway governance state (e.g. pre-Conway ppups) or could
    /// not be decoded; ``rawGovState`` always has what the node sent.
    public let govState: GovernanceState?

    /// Incremental stake distribution accumulated from UTxO entries within the current epoch.
    /// `nil` when the value could not be decoded; ``rawStakeDistr`` always has what the node sent.
    public let stakeDistr: IncrementalStake?

    /// The governance state as the node sent it, or `nil` in a value made without it.
    public let rawGovState: Primitive?

    /// The stake distribution as the node sent it, or `nil` in a value made without it.
    public let rawStakeDistr: Primitive?

    /// Certificate and delegation state (DState accounts, PState pool registrations, VState governance).
    /// Always set in a decoded value; `nil` only in a value made without it.
    public let certState: CertState?

    // MARK: - UTxO set

    /// Raw UTxO set, kept as `Primitive` to defer decoding.
    ///
    /// The wire format is a CBOR `Map TxIn TxOut` (optionally tagged).
    /// On preview/mainnet this set holds hundreds of thousands to millions of
    /// entries; eagerly materialising it into `[UTxO]` from `init(from:)` makes
    /// every `queryCurrentEpochState` / `queryDebugLedgerState` caller pay the
    /// full cost. Use `decodedUtxos()` only when you actually need the typed view.
    public let rawUtxo: Primitive

    /// Decode `rawUtxo` into typed `[UTxO]` entries on demand.
    ///
    /// - Warning: On preview/mainnet this can produce hundreds of thousands of
    ///   entries and is expensive in both time and memory. Equivalent in cost
    ///   to `cardano-cli query ledger-state`. Call only when the typed view is
    ///   actually needed.
    public func decodedUtxos() throws -> [UTxO] {
        var p = rawUtxo
        if case .cborTag(let t) = p { p = t.value }

        let pairs: [(Primitive, Primitive)]
        switch p {
        case .dict(let d):                 pairs = Array(d)
        case .orderedDict(let d):          pairs = d.map { ($0.key, $0.value) }
        case .indefiniteDictionary(let d): pairs = d.map { ($0.key, $0.value) }
        case .frozenDict(let d):           pairs = Array(d)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "EpochLedgerState.decodedUtxos: rawUtxo is not a CBOR map (got \(p))"
            )
        }

        var out: [UTxO] = []
        out.reserveCapacity(pairs.count)
        for (k, v) in pairs {
            let input  = try TransactionInput(from: k)
            let output = try TransactionOutput(from: v)
            out.append(UTxO(input: input, output: output))
        }
        return out
    }

    public init(
        deposited: UInt64 = 0,
        fees: UInt64 = 0,
        donation: UInt64 = 0,
        govState: GovernanceState? = nil,
        stakeDistr: IncrementalStake? = nil,
        certState: CertState? = nil,
        rawUtxo: Primitive = .dict([:])
    ) {
        self.deposited  = deposited
        self.fees       = fees
        self.donation   = donation
        self.govState   = govState
        self.stakeDistr = stakeDistr
        self.certState  = certState
        self.rawUtxo    = rawUtxo
        self.rawGovState = nil
        self.rawStakeDistr = nil
    }

    public init(from primitive: Primitive) throws {
        // LedgerState = [CertState, UTxOState, ...]
        guard case .list(let ls) = primitive, ls.count >= 2 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "EpochLedgerState: expected [certState, utxoState]"
            )
        }

        // UTxOState = [utxo, deposited, fees, govState, stakeDistr, donation?]
        guard case .list(let us) = ls[1], us.count == 5 || us.count == 6 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "EpochLedgerState: expected UTxOState array of 5 or 6 elements"
            )
        }
        certState = try CertState(from: ls[0])
        rawUtxo   = us[0]
        deposited = try Self.decodeUInt(us[1], label: "deposited")
        fees      = try Self.decodeUInt(us[2], label: "fees")
        donation  = us.count > 5 ? try Self.decodeUInt(us[5], label: "donation") : 0
        // These two differ between eras and node versions. A form that is not
        // known leaves them nil next to the raw value, so nothing is hidden.
        rawGovState   = us[3]
        govState      = try? GovernanceState(from: us[3])
        rawStakeDistr = us[4]
        stakeDistr    = try? IncrementalStake(from: us[4])
    }

    public func toPrimitive() throws -> Primitive {
        let certPrimitive = try (certState ?? CertState()).toPrimitive()
        let utxoState = Primitive.list([
            rawUtxo,
            .uint(UInt64(deposited)),
            .uint(UInt64(fees)),
            try govState?.toPrimitive() ?? rawGovState ?? .list([]),
            try (stakeDistr?.toPrimitive() ?? rawStakeDistr) ?? .list([]),
            .uint(UInt64(donation)),
        ])
        return .list([certPrimitive, utxoState])
    }

    private static func decodeUInt(_ p: Primitive, label: String) throws -> UInt64 {
        switch p {
        case .uint(let v): return UInt64(v)
        case .int(let v) where v >= 0: return UInt64(v)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "EpochLedgerState: \(label) must be uint"
            )
        }
    }
}

extension EpochLedgerState: Equatable {
    public static func == (lhs: EpochLedgerState, rhs: EpochLedgerState) -> Bool {
        lhs.deposited == rhs.deposited
            && lhs.fees == rhs.fees
            && lhs.donation == rhs.donation
            && lhs.rawUtxo == rhs.rawUtxo
            && lhs.govState == rhs.govState
            && lhs.stakeDistr == rhs.stakeDistr
            && lhs.certState == rhs.certState
    }
}

extension EpochLedgerState: Hashable {
    public func hash(into hasher: inout Hasher) {
        deposited.hash(into: &hasher)
        fees.hash(into: &hasher)
    }
}
