import SwiftCardanoCore

/// Parts of a ledger state, in the shapes and the order that the ledger writes them.
enum LedgerStateFixture {

    /// The bytes of a certificate state without entries.
    static let emptyCertStateBytes = hexBytes(
        """
        83\
         83 a0 a0 00\
         84 a0 a0 a0 a0\
         84 82 a0 a0 a0 a0 84 a0 a0 00 00
        """)

    /// `[VState, PState, DState]` without entries.
    static let emptyCertState = Primitive.list([
        .list([.dict([:]), .dict([:]), .uint(0)]),
        .list([.dict([:]), .dict([:]), .dict([:]), .dict([:])]),
        .list([
            .list([.dict([:]), .dict([:])]), .dict([:]), .dict([:]),
            .list([.dict([:]), .dict([:]), .uint(0), .uint(0)]),
        ]),
    ])

    /// `[stake, delegations, poolParams]` without entries.
    static let emptySnapshot = Primitive.list([.dict([:]), .dict([:]), .dict([:])])

    /// The bytes of `[mark, set, go, fee]` without entries.
    static let emptySnapshotsBytes = hexBytes("84 83 a0 a0 a0 83 a0 a0 a0 83 a0 a0 a0 00")
}
