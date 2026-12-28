import NIOCore

/// CBOR codec for the TxSubmission2 mini-protocol (NtN, protocol ID 4).
///
/// ## Wire format (CDDL subset)
///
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
///
/// The lists are written with indefinite length, also when they are empty,
/// because the reference decoder accepts no other form. Both forms are read.
public struct TxSubmission2Codec: ProtocolCodec, Sendable {
    public typealias Message = TxSubmission2Message

    public init() {}

    // MARK: - Encode

    public func encode(_ message: TxSubmission2Message, allocator: ByteBufferAllocator) throws -> ByteBuffer {
        var buf = allocator.buffer(capacity: 64)

        switch message {
        case .requestTxIds(let blocking, let ackCount, let reqCount):
            CBORLite.writeArrayHeader(count: 4, into: &buf)
            CBORLite.writeUInt(0, into: &buf)
            CBORLite.writeBool(blocking, into: &buf)
            CBORLite.writeUInt(UInt64(ackCount), into: &buf)
            CBORLite.writeUInt(UInt64(reqCount), into: &buf)

        case .replyTxIds(let entries):
            CBORLite.writeArrayHeader(count: 2, into: &buf)
            CBORLite.writeUInt(1, into: &buf)
            try writeList(entries, into: &buf) { entry, buf in
                CBORLite.writeArrayHeader(count: 2, into: &buf)
                try writeTxId(entry.eraTxId, into: &buf)
                CBORLite.writeUInt(UInt64(entry.size), into: &buf)
            }

        case .requestTxs(let ids):
            CBORLite.writeArrayHeader(count: 2, into: &buf)
            CBORLite.writeUInt(2, into: &buf)
            try writeList(ids, into: &buf) { try writeTxId($0, into: &$1) }

        case .replyTxs(let txs):
            CBORLite.writeArrayHeader(count: 2, into: &buf)
            CBORLite.writeUInt(3, into: &buf)
            try writeList(txs, into: &buf) { tx, buf in
                guard tx.era != CardanoEraIndex.byron else {
                    throw TxSubmission2Error.malformedTx(era: tx.era)
                }
                CBORLite.writeArrayHeader(count: 2, into: &buf)
                CBORLite.writeUInt(tx.era, into: &buf)
                CBORLite.writeTag(24, into: &buf)
                CBORLite.writeByteBuffer(tx.rawCBOR, into: &buf)
            }

        case .initialize:
            CBORLite.writeArrayHeader(count: 1, into: &buf)
            CBORLite.writeUInt(6, into: &buf)

        case .done:
            CBORLite.writeArrayHeader(count: 1, into: &buf)
            CBORLite.writeUInt(4, into: &buf)
        }

        return buf
    }

    // MARK: - Decode

    public func decode(_ buffer: inout ByteBuffer) throws -> TxSubmission2Message {
        var buf = buffer
        defer { buffer = buf }
        let arrayLen = try CBORLite.readArrayHeader(from: &buf)
        let tag      = try CBORLite.readUInt(from: &buf)

        switch tag {
        case 0:
            guard arrayLen == 4 else { throw TxSubmission2Error.unexpectedArrayLength(arrayLen) }
            let blocking  = try CBORLite.readBool(from: &buf)
            let ackCount  = try CBORLite.readUInt(as: UInt16.self, from: &buf)
            let reqCount  = try CBORLite.readUInt(as: UInt16.self, from: &buf)
            return .requestTxIds(blocking: blocking, ackCount: ackCount, reqCount: reqCount)

        case 1:
            guard arrayLen == 2 else { throw TxSubmission2Error.unexpectedArrayLength(arrayLen) }
            return .replyTxIds(try CBORLite.readArray(from: &buf) { buf in
                let entryLen = try CBORLite.readArrayHeader(from: &buf)
                guard entryLen == 2 else {
                    throw TxSubmission2Error.malformedTxIdEntry(arrayLength: entryLen)
                }
                let txId = try readTxId(from: &buf)
                let size = try CBORLite.readUInt(as: UInt32.self, from: &buf)
                return TxIdWithSize(id: txId.id, era: txId.era, size: size)
            })

        case 2:
            guard arrayLen == 2 else { throw TxSubmission2Error.unexpectedArrayLength(arrayLen) }
            return .requestTxs(try CBORLite.readArray(from: &buf) { try readTxId(from: &$0) })

        case 3:
            guard arrayLen == 2 else { throw TxSubmission2Error.unexpectedArrayLength(arrayLen) }
            return .replyTxs(try CBORLite.readArray(from: &buf) { try readTx(from: &$0) })

        case 4:
            guard arrayLen == 1 else { throw TxSubmission2Error.unexpectedArrayLength(arrayLen) }
            return .done

        case 6:
            guard arrayLen == 1 else { throw TxSubmission2Error.unexpectedArrayLength(arrayLen) }
            return .initialize

        default:
            throw TxSubmission2Error.unknownMessageTag(tag)
        }
    }

    // MARK: - Lists

    private func writeList<Element>(
        _ items: [Element], into buf: inout ByteBuffer,
        _ writeItem: (Element, inout ByteBuffer) throws -> Void
    ) throws {
        buf.writeInteger(UInt8(0x9F))  // list of indefinite length
        for item in items { try writeItem(item, &buf) }
        buf.writeInteger(UInt8(0xFF))  // break
    }

    // MARK: - Era forms

    private static let txIdLength = 32

    private func writeTxId(_ txId: EraTxId, into buf: inout ByteBuffer) throws {
        guard txId.id.count == Self.txIdLength else { throw TxSubmission2Error.malformedTxId }
        CBORLite.writeArrayHeader(count: 2, into: &buf)
        CBORLite.writeUInt(txId.era, into: &buf)
        if txId.era == CardanoEraIndex.byron {
            // Byron ids say what they name. 0 is a transaction.
            CBORLite.writeArrayHeader(count: 2, into: &buf)
            CBORLite.writeUInt(0, into: &buf)
        }
        CBORLite.writeByteString(txId.id, into: &buf)
    }

    private func readTxId(from buf: inout ByteBuffer) throws -> EraTxId {
        guard try CBORLite.readArrayHeader(from: &buf) == 2 else {
            throw TxSubmission2Error.malformedTxId
        }
        let era = try CBORLite.readUInt(from: &buf)
        if era == CardanoEraIndex.byron {
            guard try CBORLite.readArrayHeader(from: &buf) == 2,
                try CBORLite.readUInt(from: &buf) == 0
            else { throw TxSubmission2Error.malformedTxId }
        }
        let id = try CBORLite.readByteString(from: &buf)
        guard id.count == Self.txIdLength else { throw TxSubmission2Error.malformedTxId }
        return EraTxId(era: era, id: id)
    }

    private func readTx(from buf: inout ByteBuffer) throws -> EraTx {
        let length = try CBORLite.readArrayHeader(from: &buf)
        guard length == 2 else { throw TxSubmission2Error.unexpectedArrayLength(length) }
        let era = try CBORLite.readUInt(from: &buf)
        guard era != CardanoEraIndex.byron else { throw TxSubmission2Error.malformedTx(era: era) }
        let tag = try CBORLite.readTag(from: &buf)
        guard tag == 24 else { throw CBORError.unexpectedTag(tag) }
        return EraTx(era: era, rawCBOR: try CBORLite.readByteStringBuffer(from: &buf))
    }
}
