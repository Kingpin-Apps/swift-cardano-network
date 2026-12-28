import Foundation
import NIOCore
import SwiftCardanoCore

// MARK: - BlockFetchClient typed API

extension BlockFetchClient {

    /// Download all block bodies in the range `[from, to]` and decode each into
    /// a typed SwiftCardanoCore `EraBlock`.
    ///
    /// Equivalent to `fetch(from:to:)` but decodes the raw CBOR returned by the
    /// node into era-tagged block values.  Use this on an **NtN** connection where
    /// the node returns era-tagged block bodies.
    ///
    /// Each `ByteBuffer` delivered by the node is encoded as:
    /// ```
    /// [era, #6.24(block_cbor)]   ; Shelley+
    /// [era, bstr]                ; Byron / fallback
    /// ```
    /// This method extracts the era and block bytes, then delegates to
    /// `RawBlock.decodeEra()` which calls `EraBlock.fromBlockCBOR(data:era:)`.
    ///
    /// The answer is checked against the request: the first and the last block have
    /// the slots and hashes of the two points (a point that is `.origin` is not
    /// compared), each block names the one before it as its predecessor, and each
    /// Shelley+ body has the hash that its header gives. A peer that fails a check
    /// is disconnected. Transactions of Byron blocks are not compared with the proof
    /// in the header. The checks do not show that the points, or blocks fetched up to
    /// `.origin`, are on the honest chain.
    ///
    /// ```swift
    /// let blocks: [EraBlock] = try await connection.blockFetch.fetch(
    ///     from: .blockPoint(slot: 1_000_000, hash: startHash),
    ///     to:   .blockPoint(slot: 1_001_000, hash: endHash)
    /// )
    /// for block in blocks {
    ///     if case .conway(let b) = block {
    ///         print("Transactions: \(b.transactionBodies.count)")
    ///     }
    /// }
    /// ```
    ///
    /// - Throws: `BlockFetchError.emptyBatch` if the peer has no blocks in
    ///   range, `BlockFetchError.unexpectedBlock` or `.invalidBody` if the answer
    ///   is not the range that was asked for, a `BlockFetchDecodeError` if the era-tagged structure is
    ///   malformed, or a `CardanoCoreError` if block CBOR cannot be parsed.
    public func fetch(
        from startPoint: Point,
        to endPoint: Point
    ) async throws -> [EraBlock] {
        let rawBuffers: [ByteBuffer] = try await fetch(from: startPoint, to: endPoint)
        let blocks = try rawBuffers.map { try parseEraBlock(from: $0) }
        do {
            try Self.verify(blocks, from: startPoint, to: endPoint)
        } catch {
            channel.close(promise: nil)
            throw error
        }
        return blocks
    }

    // MARK: - Private

    /// Check that `blocks` are the blocks of the range `[start, end]`.
    private static func verify(_ blocks: [EraBlock], from start: Point, to end: Point) throws {
        var predecessor: Data?
        for (index, block) in blocks.enumerated() {
            let id = try BlockIdentity(block)
            if let predecessor, id.previousHash != predecessor {
                throw BlockFetchError.unexpectedBlock(index: index)
            }
            if index == 0, start != .origin, id.point != start {
                throw BlockFetchError.unexpectedBlock(index: index)
            }
            if index == blocks.count - 1, end != .origin, id.point != end {
                throw BlockFetchError.unexpectedBlock(index: index)
            }
            if let block = block.block,
                try block.bodyHash() != block.header.headerBody.blockBodyHash
            {
                throw BlockFetchError.invalidBody(index: index)
            }
            predecessor = id.hash
        }
    }

    /// What the header of a block says about its place in the chain.
    private struct BlockIdentity {
        /// `nil` if the slot is beyond any number a point can hold.
        let slot: UInt64?
        let hash: Data
        let previousHash: Data?

        var point: Point? { slot.map { .blockPoint(slot: $0, hash: Array(hash)) } }

        init(_ block: EraBlock) throws {
            if case .byron(let byron) = block {
                slot = Self.absoluteSlot(byron.header)
                hash = try byron.hash()
                previousHash = byron.prevHash
            } else if let block = block.block {
                slot = UInt64(block.header.headerBody.slot)
                hash = try block.hash()
                previousHash = block.header.headerBody.prevHash?.payload
            } else {
                throw BlockFetchDecodeError.unsupportedBlock
            }
        }

        /// The peer chooses the epoch, so the slot may not fit.
        private static func absoluteSlot(_ header: ByronBlockHeader) -> UInt64? {
            let epoch: UInt64
            let slotInEpoch: UInt64
            switch header {
            case .ebb(let head): (epoch, slotInEpoch) = (head.epoch, 0)
            case .bft(let head): (epoch, slotInEpoch) = (head.slotId.epoch, head.slotId.slot)
            }
            let first = epoch.multipliedReportingOverflow(by: ByronBlockHeader.mainnetEpochLength)
            let slot = first.partialValue.addingReportingOverflow(slotInEpoch)
            return first.overflow || slot.overflow ? nil : slot.partialValue
        }
    }

    /// Parse an era-tagged block buffer `[era, #6.24(block_bytes)]` into a `RawBlock`
    /// and decode it into an `EraBlock`.
    ///
    /// This mirrors the logic in `ChainSyncCodec.readWrappedBlock`.
    private func parseEraBlock(from buffer: ByteBuffer) throws -> EraBlock {
        var buf = buffer

        let arrayLen = try CBORLite.readArrayHeader(from: &buf)
        guard arrayLen == 2 else {
            throw BlockFetchDecodeError.unexpectedEraWrapperLength(arrayLen)
        }

        let era = try CBORLite.readUInt(from: &buf)

        // The block content may be tag-24 wrapped (Shelley+) or a raw byte string (Byron).
        let rawCBOR: ByteBuffer
        if let major = CBORLite.peekMajorType(from: buf), major == CBORLite.majorTag {
            let tagNum = try CBORLite.readTag(from: &buf)
            guard tagNum == 24 else { throw CBORError.unexpectedTag(tagNum) }
            rawCBOR = try CBORLite.readByteStringBuffer(from: &buf)
        } else {
            // Plain byte string (Byron / fallback).
            rawCBOR = buf
        }

        let rawBlock = RawBlock(era: era, rawCBOR: rawCBOR)
        return try rawBlock.decodeEra()
    }
}

// MARK: - Errors

/// Errors raised when decoding an era-tagged BlockFetch block body.
public enum BlockFetchDecodeError: Error, Sendable {
    /// The outer CBOR array had an unexpected number of elements (expected 2).
    case unexpectedEraWrapperLength(Int)
    /// The block has neither a Byron nor a Shelley+ form.
    case unsupportedBlock
}
