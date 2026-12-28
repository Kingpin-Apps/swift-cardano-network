import Foundation
import SwiftCardanoCore

/// The set of registered stake pool IDs (28-byte key hashes).
///
/// Returned by `GetStakePools` (query tag 16).
/// Wire format: CBOR tag-258 set (or array) of 28-byte pool key hashes.
public struct StakePools: Serializable {
    /// Stake-pool operators (bech32 `pool…` IDs; underlying 28-byte key hashes).
    public let poolOperators: [PoolOperator]

    public init(poolOperators: [PoolOperator]) {
        self.poolOperators = poolOperators
    }

    public init(from primitive: Primitive) throws {
        poolOperators = try LedgerCBOR.elements(primitive, "StakePools").map { try PoolOperator(from: $0) }
    }

    public func toPrimitive() throws -> Primitive {
        .list(try poolOperators.map { try $0.toPrimitive() })
    }

    public func hash(into hasher: inout Hasher) {
        poolOperators.hash(into: &hasher)
    }

    public static func == (lhs: StakePools, rhs: StakePools) -> Bool {
        lhs.poolOperators == rhs.poolOperators
    }
}
