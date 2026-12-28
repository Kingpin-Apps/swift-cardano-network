import Testing
import NIOCore
@testable import SwiftCardanoNetwork

// MARK: - Helpers

private let alloc = ByteBufferAllocator()
private let codec = TxSubmission2Codec()

private func roundTrip(_ msg: TxSubmission2Message) throws -> TxSubmission2Message {
    var buf = try codec.encode(msg, allocator: alloc)
    return try codec.decode(&buf)
}

private func makeTxId(byte: UInt8 = 0xAB) -> TxId {
    Array(repeating: byte, count: 32)
}

private func makeEraTxId(byte: UInt8 = 0xAB) -> EraTxId {
    EraTxId(era: CardanoEraIndex.conway, id: makeTxId(byte: byte))
}

private func makeTx(_ body: ByteBuffer = makeTxBody()) -> EraTx {
    EraTx(era: CardanoEraIndex.conway, rawCBOR: body)
}

private func makeTxBody(bytes: [UInt8] = [0x01, 0x02, 0x03, 0x04]) -> ByteBuffer {
    var buf = alloc.buffer(capacity: bytes.count)
    buf.writeBytes(bytes)
    return buf
}

// MARK: - TxSubmission2State

@Suite("TxSubmission2State") struct TxSubmission2StateTests {

    @Test func clientSpeaksFirst() throws {
        #expect(TxSubmission2State.initial.agency == .client)
        #expect(try TxSubmission2State.initial.afterSend(.initialize) == .idle)
        #expect(throws: ProtocolError.self) {
            try TxSubmission2State.initial.afterReceive(
                .requestTxIds(blocking: true, ackCount: 0, reqCount: 1))
        }
    }

    @Test func clientEndsInBlockingState() throws {
        #expect(try TxSubmission2State.txIdsBlocking.afterSend(.done) == .done)
        #expect(throws: ProtocolError.self) {
            try TxSubmission2State.txIdsNonBlocking.afterSend(.done)
        }
    }

    @Test func agencyRules() {
        #expect(TxSubmission2State.idle.agency             == .server)
        #expect(TxSubmission2State.txIdsBlocking.agency    == .client)
        #expect(TxSubmission2State.txIdsNonBlocking.agency == .client)
        #expect(TxSubmission2State.txs.agency              == .client)
        #expect(TxSubmission2State.done.agency             == .nobody)
    }

    // MARK: Receive transitions (server → client, from idle)

    @Test func idleBlockingRequestTxIdsToTxIdsBlocking() throws {
        let next = try TxSubmission2State.idle.afterReceive(
            .requestTxIds(blocking: true, ackCount: 0, reqCount: 10)
        )
        #expect(next == .txIdsBlocking)
    }

    @Test func idleNonBlockingRequestTxIdsToTxIdsNonBlocking() throws {
        let next = try TxSubmission2State.idle.afterReceive(
            .requestTxIds(blocking: false, ackCount: 2, reqCount: 5)
        )
        #expect(next == .txIdsNonBlocking)
    }

    @Test func idleRequestTxsToTxs() throws {
        let next = try TxSubmission2State.idle.afterReceive(.requestTxs([makeEraTxId()]))
        #expect(next == .txs)
    }

    @Test func idleRequestTxsEmptyToTxs() throws {
        let next = try TxSubmission2State.idle.afterReceive(.requestTxs([]))
        #expect(next == .txs)
    }

    @Test func idleDoneToDone() throws {
        let next = try TxSubmission2State.idle.afterReceive(.done)
        #expect(next == .done)
    }

    @Test func invalidReceiveFromTxIdsBlockingThrows() {
        #expect(throws: (any Error).self) {
            _ = try TxSubmission2State.txIdsBlocking.afterReceive(
                .requestTxIds(blocking: true, ackCount: 0, reqCount: 1)
            )
        }
    }

    @Test func invalidReceiveFromTxsThrows() {
        #expect(throws: (any Error).self) {
            _ = try TxSubmission2State.txs.afterReceive(.requestTxs([]))
        }
    }

    @Test func invalidReceiveFromDoneThrows() {
        #expect(throws: (any Error).self) {
            _ = try TxSubmission2State.done.afterReceive(.done)
        }
    }

    // MARK: Send transitions (client → server)

    @Test func txIdsBlockingReplyTxIdsToIdle() throws {
        let next = try TxSubmission2State.txIdsBlocking.afterSend(.replyTxIds([]))
        #expect(next == .idle)
    }

    @Test func txIdsNonBlockingReplyTxIdsToIdle() throws {
        let entries = [TxIdWithSize(id: makeTxId(), era: CardanoEraIndex.conway, size: 256)]
        let next = try TxSubmission2State.txIdsNonBlocking.afterSend(.replyTxIds(entries))
        #expect(next == .idle)
    }

    @Test func txsReplyTxsToIdle() throws {
        let next = try TxSubmission2State.txs.afterSend(.replyTxs([makeTx()]))
        #expect(next == .idle)
    }

    @Test func txsReplyTxsEmptyToIdle() throws {
        let next = try TxSubmission2State.txs.afterSend(.replyTxs([]))
        #expect(next == .idle)
    }

    @Test func invalidSendFromIdleThrows() {
        #expect(throws: (any Error).self) {
            _ = try TxSubmission2State.idle.afterSend(.replyTxIds([]))
        }
    }

    @Test func invalidSendReplyTxsFromTxIdsBlockingThrows() {
        #expect(throws: (any Error).self) {
            _ = try TxSubmission2State.txIdsBlocking.afterSend(.replyTxs([]))
        }
    }

    @Test func invalidSendFromDoneThrows() {
        #expect(throws: (any Error).self) {
            _ = try TxSubmission2State.done.afterSend(.replyTxIds([]))
        }
    }

    // MARK: Full exchange cycles

    @Test func fullTxIdsCycle() throws {
        var state: TxSubmission2State = .idle
        state = try state.afterReceive(.requestTxIds(blocking: true, ackCount: 0, reqCount: 5))
        #expect(state == .txIdsBlocking)
        state = try state.afterSend(.replyTxIds([TxIdWithSize(id: makeTxId(), era: CardanoEraIndex.conway, size: 512)]))
        #expect(state == .idle)
    }

    @Test func fullTxBodyCycle() throws {
        var state: TxSubmission2State = .idle
        state = try state.afterReceive(.requestTxs([makeEraTxId()]))
        #expect(state == .txs)
        state = try state.afterSend(.replyTxs([makeTx()]))
        #expect(state == .idle)
    }

    @Test func multipleRoundsEndingInDone() throws {
        var state: TxSubmission2State = .idle
        // Round 1: IDs
        state = try state.afterReceive(.requestTxIds(blocking: false, ackCount: 0, reqCount: 3))
        state = try state.afterSend(.replyTxIds([]))
        #expect(state == .idle)
        // Round 2: bodies
        state = try state.afterReceive(.requestTxs([makeEraTxId()]))
        state = try state.afterSend(.replyTxs([makeTx()]))
        #expect(state == .idle)
        // Done
        state = try state.afterReceive(.done)
        #expect(state == .done)
    }
}

// MARK: - TxSubmission2Codec

@Suite("TxSubmission2Codec") struct TxSubmission2CodecTests {

    // MARK: Server messages

    @Test func requestTxIdsBlockingRoundTrip() throws {
        let decoded = try roundTrip(.requestTxIds(blocking: true, ackCount: 3, reqCount: 10))
        guard case .requestTxIds(let b, let ack, let req) = decoded else {
            Issue.record("Expected .requestTxIds"); return
        }
        #expect(b   == true)
        #expect(ack == 3)
        #expect(req == 10)
    }

    @Test func requestTxIdsNonBlockingRoundTrip() throws {
        let decoded = try roundTrip(.requestTxIds(blocking: false, ackCount: 0, reqCount: 5))
        guard case .requestTxIds(let b, let ack, let req) = decoded else {
            Issue.record("Expected .requestTxIds"); return
        }
        #expect(b   == false)
        #expect(ack == 0)
        #expect(req == 5)
    }

    @Test func requestTxIdsZeroCountsRoundTrip() throws {
        let decoded = try roundTrip(.requestTxIds(blocking: true, ackCount: 0, reqCount: 0))
        guard case .requestTxIds(let b, let ack, let req) = decoded else {
            Issue.record("Expected .requestTxIds"); return
        }
        #expect(b   == true)
        #expect(ack == 0)
        #expect(req == 0)
    }

    @Test func requestTxsRoundTrip() throws {
        let ids = [makeEraTxId(byte: 0x11), makeEraTxId(byte: 0x22)]
        let decoded = try roundTrip(.requestTxs(ids))
        guard case .requestTxs(let result) = decoded else {
            Issue.record("Expected .requestTxs"); return
        }
        #expect(result.count == 2)
        #expect(result[0] == makeEraTxId(byte: 0x11))
        #expect(result[1] == makeEraTxId(byte: 0x22))
    }

    @Test func requestTxsEmptyRoundTrip() throws {
        let decoded = try roundTrip(.requestTxs([]))
        guard case .requestTxs(let ids) = decoded else {
            Issue.record("Expected .requestTxs"); return
        }
        #expect(ids.isEmpty)
    }

    @Test func doneRoundTrip() throws {
        let decoded = try roundTrip(.done)
        guard case .done = decoded else {
            Issue.record("Expected .done"); return
        }
    }

    // MARK: Client messages

    @Test func replyTxIdsEmptyRoundTrip() throws {
        let decoded = try roundTrip(.replyTxIds([]))
        guard case .replyTxIds(let entries) = decoded else {
            Issue.record("Expected .replyTxIds"); return
        }
        #expect(entries.isEmpty)
    }

    @Test func replyTxIdsWithEntriesRoundTrip() throws {
        let entries = [
            TxIdWithSize(id: makeTxId(byte: 0xAA), era: CardanoEraIndex.conway, size: 256),
            TxIdWithSize(id: makeTxId(byte: 0xBB), era: CardanoEraIndex.conway, size: 512),
        ]
        let decoded = try roundTrip(.replyTxIds(entries))
        guard case .replyTxIds(let result) = decoded else {
            Issue.record("Expected .replyTxIds"); return
        }
        #expect(result.count == 2)
        #expect(result[0].id == makeTxId(byte: 0xAA))
        #expect(result[0].size == 256)
        #expect(result[1].id == makeTxId(byte: 0xBB))
        #expect(result[1].size == 512)
    }

    @Test func replyTxIdsLargeSizeRoundTrip() throws {
        let entries = [TxIdWithSize(id: makeTxId(), era: CardanoEraIndex.conway, size: UInt32.max)]
        let decoded = try roundTrip(.replyTxIds(entries))
        guard case .replyTxIds(let result) = decoded else {
            Issue.record("Expected .replyTxIds"); return
        }
        #expect(result[0].size == UInt32.max)
    }

    @Test func replyTxsEmptyRoundTrip() throws {
        let decoded = try roundTrip(.replyTxs([]))
        guard case .replyTxs(let txs) = decoded else {
            Issue.record("Expected .replyTxs"); return
        }
        #expect(txs.isEmpty)
    }

    @Test func replyTxsWithBodiesRoundTrip() throws {
        let bodies = [
            makeTxBody(bytes: [0xCA, 0xFE]),
            makeTxBody(bytes: [0xBA, 0xBE, 0xDE, 0xAD]),
        ]
        let decoded = try roundTrip(.replyTxs(bodies.map(makeTx)))
        guard case .replyTxs(let result) = decoded else {
            Issue.record("Expected .replyTxs"); return
        }
        #expect(result.count == 2)
        #expect(result[0].rawCBOR.readableBytes == 2)
        #expect(result[1].rawCBOR.readableBytes == 4)
        var copy0 = result[0].rawCBOR
        #expect(copy0.readBytes(length: 2) == [0xCA, 0xFE])
        var copy1 = result[1].rawCBOR
        #expect(copy1.readBytes(length: 4) == [0xBA, 0xBE, 0xDE, 0xAD])
    }

    // MARK: Fixed bytes

    private static let idHex = String(repeating: "ab", count: 32)

    /// Each message, its bytes, and the same message with lists of definite length.
    private static let vectors: [(message: TxSubmission2Message, hex: String, definite: String?)] = [
        (.initialize, "8106", nil),
        (.done, "8104", nil),
        (.requestTxIds(blocking: true, ackCount: 0, reqCount: 1), "8400f50001", nil),
        (.replyTxIds([TxIdWithSize(id: makeTxId(), era: 6, size: 300)]),
            "82019f8282065820\(idHex)19012cff", "8201818282065820\(idHex)19012c"),
        (.replyTxIds([TxIdWithSize(id: makeTxId(), era: 0, size: 300)]),
            "82019f82820082005820\(idHex)19012cff", nil),
        (.replyTxIds([]), "82019fff", "820180"),
        (.requestTxs([makeEraTxId()]), "82029f82065820\(idHex)ff", "82028182065820\(idHex)"),
        (.requestTxs([]), "82029fff", "820280"),
        (.replyTxs([makeTx(ByteBuffer(bytes: [0x84, 0xa0, 0xa0, 0xf5, 0xf6]))]),
            "82039f8206d8184584a0a0f5f6ff", "8203818206d8184584a0a0f5f6"),
        (.replyTxs([]), "82039fff", "820380"),
    ]

    @Test("messages have the bytes of the reference, and both list forms are read")
    func fixedBytes() throws {
        for (message, hex, definite) in Self.vectors {
            let encoded = try codec.encode(message, allocator: alloc)
            #expect(encoded == ByteBuffer(hex: hex))
            for form in [hex, definite].compactMap({ $0 }) {
                var buffer = ByteBuffer(hex: form)
                let decoded = try codec.decode(&buffer)
                #expect(String(describing: decoded) == String(describing: message))
                #expect(buffer.readableBytes == 0)
            }
        }
    }

    @Test("counts, ids and transactions of an unknown form are refused", arguments: [
        // A list of 2^44, a bare id, a short id, a Byron id that names no
        // transaction, a bare transaction, one with another tag, a Byron one, and
        // numbers that do not fit.
        "82029b0000100000000000", "820281 5820\(idHex)", "820281 8206 41ab",
        "820281 8200 8201 5820\(idHex)", "820381 45 84a0a0f5f6",
        "820381 8206 d819 45 84a0a0f5f6", "820381 8200 d818 41 00",
        "8400f51a0001000000", "820181 82 82065820\(idHex) 1b0000000100000000",
    ])
    func refused(hex: String) {
        var buffer = ByteBuffer(hex: hex)
        #expect(throws: (any Error).self) { try codec.decode(&buffer) }
    }

    @Test("a Byron transaction or an id of a wrong length is not written")
    func notWritten() {
        #expect(throws: TxSubmission2Error.malformedTx(era: 0)) {
            try codec.encode(
                .replyTxs([EraTx(era: 0, rawCBOR: ByteBuffer())]), allocator: alloc)
        }
        #expect(throws: TxSubmission2Error.malformedTxId) {
            try codec.encode(.requestTxs([EraTxId(era: 6, id: [1])]), allocator: alloc)
        }
    }

    // MARK: Byte-level checks

    @Test func doneEncodesAsTwoBytes() throws {
        let buf = try codec.encode(.done, allocator: alloc)
        // CBOR [4] = 0x81 0x04
        #expect(buf.readableBytes == 2)
        #expect(buf.getBytes(at: buf.readerIndex, length: 2) == [0x81, 0x04])
    }

    @Test func requestTxIdsHasFourElementArray() throws {
        let buf = try codec.encode(
            .requestTxIds(blocking: true, ackCount: 0, reqCount: 1),
            allocator: alloc
        )
        var copy = buf
        let first = copy.readInteger(as: UInt8.self)
        // 0x84 = array(4)
        #expect(first == 0x84)
    }

    @Test func replyTxIdsHasTwoElementArray() throws {
        let buf = try codec.encode(.replyTxIds([]), allocator: alloc)
        var copy = buf
        let first = copy.readInteger(as: UInt8.self)
        // 0x82 = array(2)
        #expect(first == 0x82)
    }

    // MARK: Error cases

    @Test func unknownTagThrows() {
        var buf = alloc.buffer(capacity: 2)
        buf.writeBytes([0x81, 0x1E])  // [30]
        #expect(throws: (any Error).self) {
            _ = try codec.decode(&buf)
        }
    }

    @Test func wrongArrayLengthForDoneThrows() {
        // [4, 0] — done expects array of 1
        var buf = alloc.buffer(capacity: 3)
        buf.writeBytes([0x82, 0x04, 0x00])
        #expect(throws: (any Error).self) {
            _ = try codec.decode(&buf)
        }
    }

    @Test func wrongArrayLengthForRequestTxIdsThrows() {
        // [0, true, 0] — requestTxIds expects array of 4
        var buf = alloc.buffer(capacity: 4)
        buf.writeBytes([0x83, 0x00, 0xF5, 0x00])
        #expect(throws: (any Error).self) {
            _ = try codec.decode(&buf)
        }
    }

    @Test func emptyBufferThrows() {
        var buf = alloc.buffer(capacity: 0)
        #expect(throws: (any Error).self) {
            _ = try codec.decode(&buf)
        }
    }
}

// MARK: - TxSubmission2Error

@Suite("TxSubmission2Error") struct TxSubmission2ErrorTests {
    @Test func errorCases() {
        let errs: [TxSubmission2Error] = [
            .unknownMessageTag(99),
            .unexpectedArrayLength(3),
            .malformedTxIdEntry(arrayLength: 1),
        ]
        #expect(errs.count == 3)
    }
}

// MARK: - TxIdWithSize

@Suite("TxIdWithSize") struct TxIdWithSizeTests {
    @Test func storesIdAndSize() {
        let entry = TxIdWithSize(id: makeTxId(byte: 0xFF), era: CardanoEraIndex.conway, size: 1024)
        #expect(entry.id == makeTxId(byte: 0xFF))
        #expect(entry.size == 1024)
    }

    @Test func zeroSizeIsValid() {
        let entry = TxIdWithSize(id: [], era: CardanoEraIndex.conway, size: 0)
        #expect(entry.id.isEmpty)
        #expect(entry.size == 0)
    }
}
