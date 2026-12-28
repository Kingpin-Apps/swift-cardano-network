import NIOCore
import Testing

@testable import SwiftCardanoNetwork

/// `count` copies of `unit`, then `end`.
private func nested(_ unit: String, _ count: Int, then end: String) -> ByteBuffer {
    let unit = hexBytes(unit)
    var bytes: [UInt8] = []
    for _ in 0..<count { bytes += unit }
    return ByteBuffer(bytes: bytes + hexBytes(end))
}

// MARK: - Lengths and counts

@Suite("CBORLite lengths a buffer cannot hold")
struct CBORLiteLengthTests {

    /// The initial byte of every item that has a length or a count, with an 8-byte argument.
    static let heads = ["5b", "7b", "9b", "bb"]

    @Test("skipValue: a length of 2^63 or more throws", arguments: heads)
    func skipValueHugeLength(head: String) {
        for (hex, value) in [("8000000000000000", UInt64(1) << 63), ("ffffffffffffffff", .max)] {
            var buf = ByteBuffer(hex: head + hex)
            #expect(throws: CBORError.lengthOutOfRange(value)) {
                try CBORLite.skipValue(in: &buf)
            }
        }
    }

    @Test("skipValue: a chunk length of 2^63 or more throws", arguments: ["5f5b", "7f7b"])
    func skipValueHugeChunk(head: String) {
        var buf = ByteBuffer(hex: head + "8000000000000000")
        #expect(throws: CBORError.lengthOutOfRange(1 << 63)) { try CBORLite.skipValue(in: &buf) }
    }

    @Test("The readers throw for a length of 2^63 or more")
    func readersHugeLength() {
        let error = CBORError.lengthOutOfRange(1 << 63)
        let length = "8000000000000000"
        var bytes = ByteBuffer(hex: "5b" + length)
        #expect(throws: error) { try CBORLite.readByteString(from: &bytes) }
        bytes = ByteBuffer(hex: "5b" + length)
        #expect(throws: error) { try CBORLite.readByteStringBuffer(from: &bytes) }
        var chunk = ByteBuffer(hex: "5f5b" + length)
        #expect(throws: error) { try CBORLite.readByteStringBuffer(from: &chunk) }
        var text = ByteBuffer(hex: "7b" + length)
        #expect(throws: error) { try CBORLite.readText(from: &text) }
        var array = ByteBuffer(hex: "9b" + length)
        #expect(throws: error) { try CBORLite.readArrayHeader(from: &array) }
        var map = ByteBuffer(hex: "bb" + length)
        #expect(throws: error) { try CBORLite.readMapHeader(from: &map) }
    }

    @Test(
        "A length above the bytes received asks for more bytes",
        arguments: heads, ["00000000000000ff", "0000100000000000", "7fffffffffffffff"])
    func unfinishedValue(head: String, length: String) {
        var buf = ByteBuffer(hex: head + length + "0000")
        #expect(throws: CBORError.truncated) { try CBORLite.skipValue(in: &buf) }
    }

    @Test("A huge count neither traps nor reserves memory", arguments: [
        "0000100000000000", "7fffffffffffffff",
    ])
    func hugeCount(count: String) {
        var array = ByteBuffer(hex: "9b" + count + "0102")
        #expect(throws: CBORError.truncated) {
            try CBORLite.readArray(from: &array) { try CBORLite.readUInt(from: &$0) }
        }
        var map = ByteBuffer(hex: "bb" + count + "0102")
        #expect(throws: CBORError.truncated) {
            try CBORLite.forEachMapEntry(in: &map) { buf in
                _ = try CBORLite.readUInt(from: &buf)
                _ = try CBORLite.readUInt(from: &buf)
            }
        }
    }
}

// MARK: - Definite and indefinite forms

@Suite("CBORLite definite and indefinite lengths")
struct CBORLiteIndefiniteLengthTests {

    @Test("readArray reads both forms and leaves the bytes after it", arguments: [
        "8301020307", "9f010203ff07",
    ])
    func arrays(hex: String) throws {
        var buf = ByteBuffer(hex: hex)
        #expect(try CBORLite.readArray(from: &buf) { try CBORLite.readUInt(from: &$0) } == [1, 2, 3])
        #expect(try CBORLite.readUInt(from: &buf) == 7)
    }

    @Test("forEachMapEntry reads both forms", arguments: ["a20102030407", "bf01020304ff07"])
    func maps(hex: String) throws {
        var buf = ByteBuffer(hex: hex)
        var entries: [UInt64] = []
        try CBORLite.forEachMapEntry(in: &buf) { buf in
            entries.append(try CBORLite.readUInt(from: &buf))
            entries.append(try CBORLite.readUInt(from: &buf))
        }
        #expect(entries == [1, 2, 3, 4])
        #expect(try CBORLite.readUInt(from: &buf) == 7)
    }

    @Test("Strings are read in both forms")
    func strings() throws {
        for hex in ["43010203", "5f4101420203ff"] {
            var buf = ByteBuffer(hex: hex)
            #expect(try CBORLite.readByteString(from: &buf) == [1, 2, 3])
        }
        for hex in ["63616263", "7f6161626263ff"] {
            var buf = ByteBuffer(hex: hex)
            #expect(try CBORLite.readText(from: &buf) == "abc")
        }
    }

    @Test("An indefinite form without its end asks for more bytes", arguments: [
        "9f", "9f01", "bf", "bf01", "bf0102", "5f", "5f4101", "7f6161", "9f8101",
    ])
    func unfinished(hex: String) {
        var buf = ByteBuffer(hex: hex)
        #expect(throws: CBORError.truncated) { try CBORLite.skipValue(in: &buf) }
    }

    @Test("readArray asks for more bytes when the break has not arrived")
    func unfinishedArray() {
        var buf = ByteBuffer(hex: "9f0102")
        #expect(throws: CBORError.truncated) {
            try CBORLite.readArray(from: &buf) { try CBORLite.readUInt(from: &$0) }
        }
    }

    @Test("A break where a value belongs throws", arguments: ["ff", "81ff", "a101ff", "bf01ff", "c1ff"])
    func misplacedBreak(hex: String) {
        var buf = ByteBuffer(hex: hex)
        #expect(throws: CBORError.typeMismatch(expected: "value", got: 0xFF)) {
            try CBORLite.skipValue(in: &buf)
        }
    }

    @Test("Text that is not UTF-8 throws")
    func invalidText() {
        var buf = ByteBuffer(hex: "62c328")
        #expect(throws: CBORError.invalidUTF8) { try CBORLite.readText(from: &buf) }
    }
}

// MARK: - Integers

@Suite("CBORLite integers")
struct CBORLiteIntegerTests {

    @Test("skipValue passes over any 64-bit integer and float", arguments: [
        "1b7fffffffffffffff", "1b8000000000000000", "1bffffffffffffffff",
        "3b8000000000000000", "3bffffffffffffffff",
        "fbc010000000000000", "fbffffffffffffffff", "f6", "f820",
    ])
    func skipLargeValues(hex: String) throws {
        var buf = ByteBuffer(hex: "82" + hex + hex + "07")
        try CBORLite.skipValue(in: &buf)
        #expect(try CBORLite.readUInt(from: &buf) == 7)
    }

    @Test("Narrow reads accept the largest value that fits and refuse the next one")
    func narrowing() throws {
        var fits = ByteBuffer(hex: "18ff 19ffff 1affffffff")
        #expect(try CBORLite.readUInt(as: UInt8.self, from: &fits) == .max)
        #expect(try CBORLite.readUInt(as: UInt16.self, from: &fits) == .max)
        #expect(try CBORLite.readUInt(as: UInt32.self, from: &fits) == .max)

        var tooLarge = ByteBuffer(hex: "190100 1a00010000 1b0000000100000000")
        #expect(throws: CBORError.integerOutOfRange(value: 1 << 8, bits: 8)) {
            try CBORLite.readUInt(as: UInt8.self, from: &tooLarge)
        }
        #expect(throws: CBORError.integerOutOfRange(value: 1 << 16, bits: 16)) {
            try CBORLite.readUInt(as: UInt16.self, from: &tooLarge)
        }
        #expect(throws: CBORError.integerOutOfRange(value: 1 << 32, bits: 32)) {
            try CBORLite.readUInt(as: UInt32.self, from: &tooLarge)
        }
    }

    @Test("Signed integers round trip, and one outside Int64 throws")
    func signed() throws {
        for value in [Int64.min, -5, -1, 0, 5, Int64.max] {
            var buf = ByteBuffer()
            CBORLite.writeInt64(value, into: &buf)
            #expect(try CBORLite.readInt64(from: &buf) == value)
        }
        for hex in ["1b8000000000000000", "3b8000000000000000"] {
            var buf = ByteBuffer(hex: hex)
            #expect(throws: CBORError.integerOutOfRange(value: 1 << 63, bits: 64)) {
                try CBORLite.readInt64(from: &buf)
            }
        }
    }
}

// MARK: - Nesting

@Suite("CBORLite nesting")
struct CBORLiteNestingTests {

    /// The bytes that open one level, and the value that ends the innermost level.
    static let forms = [("81", "00"), ("c1", "00"), ("a100", "00"), ("9f", "ff"), ("bf00", "ff")]

    /// `depth` levels of the form `index`, all closed.
    private func value(form index: Int, depth: Int) -> ByteBuffer {
        let (open, end) = Self.forms[index]
        // An indefinite container needs one break for each level.
        guard end == "ff" else { return nested(open, depth, then: end) }
        return nested(open, depth, then: "00" + String(repeating: "ff", count: depth))
    }

    @Test("A value at the limit is read, and one more level throws", arguments: forms.indices)
    func limit(form: Int) throws {
        var atLimit = value(form: form, depth: 64)
        try CBORLite.skipValue(in: &atLimit, maxDepth: 64)
        #expect(atLimit.readableBytes == 0)

        var tooDeep = value(form: form, depth: 65)
        #expect(throws: CBORError.nestingTooDeep(limit: 64)) {
            try CBORLite.skipValue(in: &tooDeep, maxDepth: 64)
        }
    }

    @Test("Nesting as deep as a transaction can hold is read", arguments: forms.indices)
    func deepLedgerData(form: Int) throws {
        var buf = value(form: form, depth: 16_384)
        try CBORLite.skipValue(in: &buf)
        #expect(buf.readableBytes == 0)
    }

    @Test("Endless nesting throws and does not overflow the stack", arguments: forms.indices)
    func endless(form: Int) {
        var buf = nested(Self.forms[form].0, 200_000, then: "")
        #expect(throws: CBORError.nestingTooDeep(limit: CBORLite.maxNestingDepth)) {
            try CBORLite.skipValue(in: &buf)
        }
    }

    @Test("Empty and mixed containers end where they should")
    func mixedContainers() throws {
        var buf = ByteBuffer(hex: "84 80 a0 a2 01 9f 02 bf 03 04 ff ff 05 c1 81 06 9f ff 07")
        try CBORLite.skipValue(in: &buf)
        #expect(try CBORLite.readUInt(from: &buf) == 7)
    }
}
