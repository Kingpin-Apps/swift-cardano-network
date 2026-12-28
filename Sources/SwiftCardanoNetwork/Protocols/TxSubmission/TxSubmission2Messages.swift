import NIOCore

// MARK: - Primitive types

/// A 32-byte Cardano transaction identifier.
public typealias TxId = [UInt8]

/// A transaction identifier with the era whose rules the transaction follows,
/// and the size of the transaction in bytes.
/// Sent in `replyTxIds` so the remote peer can budget its download requests.
public struct TxIdWithSize: Sendable {
    /// The 32-byte hash of the transaction body.
    public let id: TxId
    /// The era index, from `CardanoEraIndex`.
    public let era: UInt64
    public let size: UInt32

    /// - Parameter era: The era of the transaction, from `CardanoEraIndex`. The
    ///   remote refuses an id with the wrong era.
    public init(id: TxId, era: UInt64, size: UInt32) {
        self.id = id
        self.era = era
        self.size = size
    }

    var eraTxId: EraTxId { EraTxId(era: era, id: id) }
}

/// A transaction identifier with its era index, as peers name transactions.
public struct EraTxId: Sendable, Hashable {
    /// The era index, from `CardanoEraIndex`.
    public let era: UInt64
    public let id: TxId

    public init(era: UInt64, id: TxId) {
        self.era = era
        self.id = id
    }
}

/// The CBOR of a transaction with its era index.
public struct EraTx: Sendable, Equatable {
    /// The era index, from `CardanoEraIndex`.
    public let era: UInt64
    public let rawCBOR: ByteBuffer

    public init(era: UInt64, rawCBOR: ByteBuffer) {
        self.era = era
        self.rawCBOR = rawCBOR
    }
}

// MARK: - Protocol messages

/// The complete TxSubmission2 mini-protocol message set (NtN only, protocol ID 4).
///
/// TxSubmission2 is **pull-based**: after the local peer has said that it is
/// ready, the remote node drives the exchange by asking for transaction IDs and
/// bodies. The local peer maintains a mempool and responds to these requests.
///
/// ## Wire tags
/// ```
/// msgRequestTxIds = [0, bool, uint16, uint16]        ; blocking, ackCount, reqCount
/// msgReplyTxIds   = [1, [_ *[txId, uint32]]]         ; (txId, byteSize)
/// msgRequestTxs   = [2, [_ *txId]]
/// msgReplyTxs     = [3, [_ *tx]]
/// msgDone         = [4]
/// msgInit         = [6]
///
/// txId = [era, bstr]                                 ; Shelley and later
///      / [0, [0, bstr]]                              ; Byron
/// tx   = [era, #6.24(bstr)]                          ; Shelley and later
/// ```
public enum TxSubmission2Message: Sendable {
    // Server → Client (node requests)
    /// Ask for up to `reqCount` new transaction IDs, acknowledging `ackCount`
    /// previously advertised IDs. If `blocking` is true the client may wait
    /// until at least one new transaction is available before replying.
    case requestTxIds(blocking: Bool, ackCount: UInt16, reqCount: UInt16)
    /// Ask for the full bodies of the listed transaction IDs.
    case requestTxs([EraTxId])

    // Client → Server (local peer replies)
    /// The first message of the protocol. The node asks for nothing before it.
    case initialize
    /// Advertise transaction IDs with their sizes.
    case replyTxIds([TxIdWithSize])
    /// Provide the requested transactions.
    case replyTxs([EraTx])
    /// Terminate the protocol, in place of the reply to a blocking request.
    case done
}

// MARK: - Errors

public enum TxSubmission2Error: Error, Sendable, Equatable {
    case unknownMessageTag(UInt64)
    case unexpectedArrayLength(Int)
    case malformedTxIdEntry(arrayLength: Int)
    /// A transaction ID is not in the form of its era.
    case malformedTxId
    /// A transaction is not in the form of its era. Byron transactions cannot
    /// be exchanged.
    case malformedTx(era: UInt64)
    /// The peer acknowledged more IDs than it was sent and had not acknowledged.
    case acknowledgedTooMany(acknowledged: Int, outstanding: Int)
    /// The peer asked for no IDs without acknowledging any, or for no IDs in a
    /// blocking request.
    case requestedNothing
    /// The peer sent a blocking request while IDs are outstanding, or a
    /// non-blocking one while none are.
    case wrongRequestMode(blocking: Bool)
    /// The peer asked for a transaction that is not outstanding, or again for one
    /// that it had asked for.
    case requestedUnknownTx(TxId)
    /// The provider returned more items than it was asked for.
    case providerReturnedTooMany(count: Int, limit: Int)
    /// The provider left out some of the transactions, and the one at `index` of
    /// its answer cannot be matched with an ID that was asked for.
    case providerReturnedUnknownTx(index: Int)
    /// `run(provider:)` was called again on the same connection. The protocol
    /// can run once, because it cannot be resumed after it was left.
    case alreadyStarted
}
