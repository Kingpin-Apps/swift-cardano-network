import Foundation
import NIOCore
import SwiftCardanoCore

extension RawBlock {

    /// Makes the value for a full block, which is sent as `[tag, block]`.
    ///
    /// The tag of a full block is not the era index that headers have: 0 is a Byron
    /// epoch boundary block, 1 a Byron main block, and 2 (Shelley) to 7 (Conway) are
    /// one higher than the index. The same holds for the eras after Conway, whose blocks
    /// can be passed on although `decodeEra()` cannot read them.
    ///
    /// - Parameters:
    ///   - tag: The first element.
    ///   - block: The bytes of the second element.
    ///   - tagged: The bytes of the whole array. A Byron block keeps them, because
    ///     only the tag tells the two kinds of Byron block apart.
    init(blockTag tag: UInt64, block: ByteBuffer, tagged: ByteBuffer) {
        switch tag {
        case 0, 1: self.init(era: 0, rawCBOR: tagged)
        default:   self.init(era: tag - 1, rawCBOR: block)
        }
    }

    /// Decode this raw CBOR block into a fully-typed SwiftCardanoCore `Block`.
    ///
    /// Use this on an **NtC** connection, which delivers full Shelley+ block bodies
    /// as a 5-element CBOR array `[header, bodies, witnessSets, auxiliaryData, invalidTxIndices]`.
    ///
    /// For era-aware decoding (including Byron) use `decodeEra()`.
    ///
    /// - Throws: `CardanoCoreError.deserializeError` if the bytes are not a valid block.
    public func decode() throws -> Block {
        let data = Data(rawCBOR.readableBytesView)
        return try Block.fromCBOR(data: data)
    }

    /// Decode this raw CBOR block into an era-tagged `EraBlock`.
    ///
    /// Works for all eras including Byron. The `era` field on `RawBlock` is used
    /// to dispatch to the correct decoder; `rawCBOR` must contain the unwrapped
    /// block bytes (tag-24 already stripped by the codec). For Byron these are the
    /// bytes of `[tag, block]`, where the tag is 0 for an epoch boundary block and
    /// 1 for a main block.
    ///
    /// - Throws: `RawBlockError.unsupportedEra` for an era after Conway, or
    ///   `CardanoCoreError.deserializeError` if the bytes cannot be parsed.
    public func decodeEra() throws -> EraBlock {
        guard era <= CardanoEraIndex.conway else { throw RawBlockError.unsupportedEra(era) }
        let data = Data(rawCBOR.readableBytesView)
        return try EraBlock.fromBlockCBOR(data: data, era: era)
    }

    /// Decode this raw CBOR header into a typed `Header` from SwiftCardanoCore.
    ///
    /// Use this on an **NtN** connection, which delivers block headers only.
    /// Real Cardano nodes send NtN headers in a nested format:
    /// `[[era, #6.24(header_bytes)], kes_sig]`. This method handles both that
    /// format and the direct `[header_body, kes_sig]` format.
    ///
    /// Byron headers (era 0) cannot be decoded as a typed `Header` and will throw
    /// `BlockHeaderError.byronHeaderNotSupported`. Use `decodeEraHeader()` instead,
    /// which returns an `EraBlockHeader` covering all eras including Byron.
    ///
    /// - Throws: `BlockHeaderError`, `CBORError`, or `CardanoCoreError` on failure.
    public func decodeHeader() throws -> Header {
        return try Header(rawBlock: self)
    }

    /// Decode this raw CBOR header into an era-tagged `EraBlockHeader`.
    ///
    /// Works for all eras including Byron. For era 0, returns
    /// `.byron(.ebb(_))` or `.byron(.bft(_))` with all fields parsed. For eras
    /// 1–6 (Shelley+), returns the appropriate typed `Header` wrapped in the
    /// matching era case.
    ///
    /// Use this on an **NtN** connection (`NodeToNodeConnection`).
    ///
    /// - Throws: `BlockHeaderError`, `CBORError`, or `CardanoCoreError` on failure.
    public func decodeEraHeader() throws -> EraBlockHeader {
        return try EraBlockHeader(rawBlock: self)
    }
}

// MARK: - Errors

/// Errors raised when decoding a full block.
public enum RawBlockError: Error, Sendable, Equatable {
    /// The block is from an era after Conway. The value is the era index, `RawBlock.era`.
    case unsupportedEra(UInt64)
}
