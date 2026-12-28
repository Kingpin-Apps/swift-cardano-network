import NIOCore

// MARK: - Primitive types

/// A 32-byte block header hash.
public typealias BlockHash = [UInt8]

/// A point on the chain: either the genesis origin or a concrete (slot, hash) pair.
public enum Point: Sendable, Equatable {
    case origin
    case blockPoint(slot: UInt64, hash: BlockHash)
}

extension Point: CustomStringConvertible {
    public var description: String {
        switch self {
        case .origin:                        return "origin"
        case .blockPoint(let s, let h):      return "(\(s), \(h.hexString))"
        }
    }
}

/// The last known tip reported by the server.
public struct Tip: Sendable {
    public let point: Point
    public let blockNo: UInt64

    public init(point: Point, blockNo: UInt64) {
        self.point = point
        self.blockNo = blockNo
    }
}

/// The raw block (or header) carried in a `RollForward` message.
///
/// `era` follows the Cardano era numbering:
/// ```
/// Byron=0  Shelley=1  Allegra=2  Mary=3  Alonzo=4  Babbage=5  Conway=6
/// ```
/// Full blocks are sent with another number, the block tag (0 and 1 for Byron, 2 for
/// Shelley to 7 for Conway). The library converts it.
///
/// `rawCBOR` is the serialised block or header. For a full Byron block it is the whole
/// `[tag, block]` array, because the tag tells an epoch boundary block (0) from a main
/// block (1). Decode with `swift-cardano-core`.
public struct RawBlock: @unchecked Sendable {
    public let era: UInt64
    public var rawCBOR: ByteBuffer

    public init(era: UInt64, rawCBOR: ByteBuffer) {
        self.era = era
        self.rawCBOR = rawCBOR
    }
}

// MARK: - ChainSync messages

/// The complete ChainSync mini-protocol message set (NtN and NtC).
///
/// `HeaderOrBlock` is `RawBlock` in both cases: for NtN the payload is a block
/// header; for NtC it is a full block. Callers distinguish by the `mode` they
/// configured on `ChainSyncClient`.
public enum ChainSyncMessage: Sendable {
    // Client → Server
    case requestNext
    case findIntersect([Point])
    case done

    // Server → Client
    case awaitReply
    case rollForward(RawBlock, Tip)
    case rollBackward(Point, Tip)
    case intersectFound(Point, Tip)
    case intersectNotFound(Tip)
}

// MARK: - Hex

extension Point {
    /// The block hash as lowercase hex, or `nil` for `.origin`.
    public var hashHex: String? {
        guard case .blockPoint(_, let hash) = self else { return nil }
        return hash.hexString
    }

    /// The slot number, or `nil` for `.origin`.
    public var slot: UInt64? {
        guard case .blockPoint(let slot, _) = self else { return nil }
        return slot
    }
}

// MARK: - Helpers

private extension [UInt8] {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
