import NIOCore

/// Minimal CBOR encode/decode utilities for the Ouroboros protocol messages.
///
/// This is **not** a complete CBOR implementation. It covers only the subset of
/// CBOR used by Cardano's NtC/NtN protocol message payloads. Replace with
/// `swift-cardano-core` when that package is integrated.
///
/// All functions are `internal` — they are shared across codec implementations
/// within `CardanoNetwork` but are not part of the public API.
///
/// ## Reading bytes from a peer
///
/// The other side of a connection chooses every byte, so no reader may trap:
///
/// - `CBORError.truncated` means "the value is well formed so far, but its end has
///   not arrived". The protocol driver answers it by waiting for the next segment.
///   Every other error means that more bytes cannot help.
/// - A length or count is wire data. It is never used to reserve memory, and one
///   that no buffer can hold throws `CBORError.lengthOutOfRange`.
/// - Lists and maps are written with a definite or an indefinite length. Read them
///   with `readArray`, `forEachArrayItem` or `forEachMapEntry`, which take both.
///   Only a fixed-size record is read with `readArrayHeader`.
enum CBORLite {

    /// The deepest nesting `skipValue` follows by default.
    ///
    /// The ledger has no depth limit for Plutus data, metadata and native scripts,
    /// so only the transaction size bounds their nesting: at one byte for each
    /// level, a 16 KiB transaction holds about 16,000. The limit is well above that,
    /// so that a block from an honest node is never refused.
    static let maxNestingDepth = 65_536

    /// The deepest nesting accepted in a block header, which has a fixed shape.
    static let maxHeaderNestingDepth = 64

    // MARK: - CBOR major types

    static let majorUInt: UInt8 = 0
    static let majorNInt: UInt8 = 1
    static let majorByteString: UInt8 = 2
    static let majorTextString: UInt8 = 3
    static let majorArray: UInt8 = 4
    static let majorMap: UInt8 = 5
    static let majorTag: UInt8 = 6
    static let majorSimple: UInt8 = 7

    /// Ends an indefinite-length string, array or map.
    private static let breakByte: UInt8 = 0xFF

    // MARK: - Write helpers

    static func writeUInt(_ v: UInt64, into buf: inout ByteBuffer) {
        writeHead(major: majorUInt, info: v, into: &buf)
    }

    /// Write a signed integer in the form `readInt64` reads.
    static func writeInt64(_ v: Int64, into buf: inout ByteBuffer) {
        // `~v` is `-1 - v`, the argument CBOR stores for a negative integer.
        writeHead(
            major: v < 0 ? majorNInt : majorUInt, info: UInt64(v < 0 ? ~v : v), into: &buf)
    }

    static func writeNInt(_ v: UInt64, into buf: inout ByteBuffer) {
        writeHead(major: majorNInt, info: v, into: &buf)
    }

    static func writeByteString(_ bytes: [UInt8], into buf: inout ByteBuffer) {
        writeHead(major: majorByteString, info: UInt64(bytes.count), into: &buf)
        buf.writeBytes(bytes)
    }

    static func writeByteBuffer(_ source: ByteBuffer, into buf: inout ByteBuffer) {
        var src = source
        writeHead(major: majorByteString, info: UInt64(src.readableBytes), into: &buf)
        buf.writeBuffer(&src)
    }

    static func writeText(_ s: String, into buf: inout ByteBuffer) {
        let bytes = Array(s.utf8)
        writeHead(major: majorTextString, info: UInt64(bytes.count), into: &buf)
        buf.writeBytes(bytes)
    }

    static func writeArrayHeader(count: Int, into buf: inout ByteBuffer) {
        writeHead(major: majorArray, info: UInt64(count), into: &buf)
    }

    static func writeMapHeader(count: Int, into buf: inout ByteBuffer) {
        writeHead(major: majorMap, info: UInt64(count), into: &buf)
    }

    static func writeTag(_ tag: UInt64, into buf: inout ByteBuffer) {
        writeHead(major: majorTag, info: tag, into: &buf)
    }

    static func writeBool(_ v: Bool, into buf: inout ByteBuffer) {
        buf.writeInteger(v ? UInt8(0xF5) : UInt8(0xF4))
    }

    static func writeNull(into buf: inout ByteBuffer) {
        buf.writeInteger(UInt8(0xF6))
    }

    // MARK: - Read helpers

    /// Peek at the major type of the next value without consuming any bytes.
    static func peekMajorType(from buf: ByteBuffer) -> UInt8? {
        buf.getInteger(at: buf.readerIndex, as: UInt8.self).map { $0 >> 5 }
    }

    /// Return `true` if the next byte is the CBOR null simple value (0xF6) without consuming it.
    static func peekIsNull(_ buf: ByteBuffer) -> Bool {
        buf.getInteger(at: buf.readerIndex, as: UInt8.self) == 0xF6
    }

    /// Return `true` if the next byte is the CBOR break code (0xFF) without consuming it.
    static func peekIsBreak(_ buf: ByteBuffer) -> Bool {
        buf.getInteger(at: buf.readerIndex, as: UInt8.self) == breakByte
    }

    /// Finish reading a fixed-size array whose header gave `count`.
    ///
    /// An indefinite-length array (`count == -1`) ends with a break byte, which must
    /// be there. A definite-length array has nothing left to read.
    static func readArrayEnd(count: Int, from buf: inout ByteBuffer) throws {
        guard count == -1 else { return }
        let b = try readByte(from: &buf)
        guard b == breakByte else { throw CBORError.typeMismatch(expected: "break", got: b) }
    }

    /// Consume the CBOR null simple value (0xF6).
    static func readNull(from buf: inout ByteBuffer) throws {
        let b = try readByte(from: &buf)
        guard b == 0xF6 else { throw CBORError.typeMismatch(expected: "null", got: b) }
    }

    /// Read and return an unsigned integer (major type 0).
    static func readUInt(from buf: inout ByteBuffer) throws -> UInt64 {
        let initial = try readByte(from: &buf)
        guard (initial >> 5) == majorUInt else {
            throw CBORError.typeMismatch(expected: "uint", got: initial)
        }
        return try readAdditionalInfo(initial & 0x1F, from: &buf)
    }

    /// Read an unsigned integer that has to fit in `T`.
    ///
    /// - Throws: `CBORError.integerOutOfRange` if the value is too large for `T`.
    static func readUInt<T: FixedWidthInteger & UnsignedInteger>(
        as type: T.Type, from buf: inout ByteBuffer
    ) throws -> T {
        let value = try readUInt(from: &buf)
        guard let narrow = T(exactly: value) else {
            throw CBORError.integerOutOfRange(value: value, bits: T.bitWidth)
        }
        return narrow
    }

    /// Read and return a byte string (major type 2) as `[UInt8]`.
    /// Supports both definite-length and indefinite-length (chunked) encoding.
    static func readByteString(from buf: inout ByteBuffer) throws -> [UInt8] {
        Array(try readByteStringBuffer(from: &buf).readableBytesView)
    }

    /// Read and return a byte string (major type 2) as a `ByteBuffer` slice.
    /// Supports both definite-length and indefinite-length (chunked) encoding.
    static func readByteStringBuffer(from buf: inout ByteBuffer) throws -> ByteBuffer {
        try readString(major: majorByteString, expected: "bytes", from: &buf)
    }

    /// Read and return a text string (major type 3).
    /// Supports both definite-length and indefinite-length (chunked) encoding.
    static func readText(from buf: inout ByteBuffer) throws -> String {
        let bytes = try readString(major: majorTextString, expected: "text", from: &buf)
        guard let text = String(bytes: bytes.readableBytesView, encoding: .utf8) else {
            throw CBORError.invalidUTF8
        }
        return text
    }

    private static func readString(
        major: UInt8, expected: String, from buf: inout ByteBuffer
    ) throws -> ByteBuffer {
        let initial = try readByte(from: &buf)
        guard (initial >> 5) == major else {
            throw CBORError.typeMismatch(expected: expected, got: initial)
        }
        let info = initial & 0x1F
        guard info == 31 else { return try readStringContent(info, from: &buf) }

        // Indefinite-length: collect definite chunks until the break byte.
        var result = ByteBuffer()
        while true {
            let next = try readByte(from: &buf)
            if next == breakByte { return result }
            guard (next >> 5) == major else {
                throw CBORError.typeMismatch(expected: "\(expected) chunk", got: next)
            }
            var chunk = try readStringContent(next & 0x1F, from: &buf)
            result.writeBuffer(&chunk)
        }
    }

    /// Read the length given by `info`, then that many bytes.
    private static func readStringContent(
        _ info: UInt8, from buf: inout ByteBuffer
    ) throws -> ByteBuffer {
        let length = try readLength(info, from: &buf)
        guard buf.readableBytes >= length, let slice = buf.readSlice(length: length) else {
            throw CBORError.truncated
        }
        return slice
    }

    /// Read an array header (major type 4); returns the element count, or -1 for
    /// indefinite-length.
    ///
    /// Use this for a record with a known number of elements, and compare the result
    /// with that number. A caller that accepts -1 reads the end of the record with
    /// `readArrayEnd`. The count is what the peer claims, so do not loop over it or
    /// reserve memory for it: use `readArray` or `forEachArrayItem` for a list.
    static func readArrayHeader(from buf: inout ByteBuffer) throws -> Int {
        try readContainerHeader(major: majorArray, expected: "array", from: &buf)
    }

    /// Read a map header (major type 5); returns the pair count, or -1 for
    /// indefinite-length. Use `forEachMapEntry` to read a map with its entries.
    static func readMapHeader(from buf: inout ByteBuffer) throws -> Int {
        try readContainerHeader(major: majorMap, expected: "map", from: &buf)
    }

    private static func readContainerHeader(
        major: UInt8, expected: String, from buf: inout ByteBuffer
    ) throws -> Int {
        let initial = try readByte(from: &buf)
        guard (initial >> 5) == major else {
            throw CBORError.typeMismatch(expected: expected, got: initial)
        }
        let info = initial & 0x1F
        if info == 31 { return -1 }  // indefinite-length
        return try readLength(info, from: &buf)
    }

    // MARK: - Lists and maps of either length

    /// Read an array of definite or indefinite length, and call `readItem` once for
    /// each element. `readItem` has to consume exactly one element.
    static func forEachArrayItem(
        in buf: inout ByteBuffer, _ readItem: (inout ByteBuffer) throws -> Void
    ) throws {
        let count = try readArrayHeader(from: &buf)
        try repeatForEach(count: count, in: &buf, readItem)
    }

    /// Read an array of definite or indefinite length into a Swift array.
    static func readArray<Element>(
        from buf: inout ByteBuffer, _ readItem: (inout ByteBuffer) throws -> Element
    ) throws -> [Element] {
        var items: [Element] = []
        try forEachArrayItem(in: &buf) { items.append(try readItem(&$0)) }
        return items
    }

    /// Read a map of definite or indefinite length, and call `readEntry` once for
    /// each entry. `readEntry` has to consume exactly one key and one value.
    static func forEachMapEntry(
        in buf: inout ByteBuffer, _ readEntry: (inout ByteBuffer) throws -> Void
    ) throws {
        let count = try readMapHeader(from: &buf)
        try repeatForEach(count: count, in: &buf, readEntry)
    }

    /// Call `body` `count` times, or up to the break byte if `count` is -1.
    ///
    /// Each call consumes at least one byte or throws, so a count that is larger than
    /// the buffer ends with `CBORError.truncated` when the bytes run out.
    private static func repeatForEach(
        count: Int, in buf: inout ByteBuffer, _ body: (inout ByteBuffer) throws -> Void
    ) throws {
        guard count == -1 else {
            for _ in 0..<count { try body(&buf) }
            return
        }
        while true {
            guard buf.readableBytes > 0 else { throw CBORError.truncated }
            if peekIsBreak(buf) {
                buf.moveReaderIndex(forwardBy: 1)
                return
            }
            try body(&buf)
        }
    }

    // MARK: - Tags, signed integers and booleans

    /// Read a CBOR tag (major type 6); returns the tag number.
    static func readTag(from buf: inout ByteBuffer) throws -> UInt64 {
        let initial = try readByte(from: &buf)
        guard (initial >> 5) == majorTag else {
            throw CBORError.typeMismatch(expected: "tag", got: initial)
        }
        return try readAdditionalInfo(initial & 0x1F, from: &buf)
    }

    /// Read a signed integer (major type 0 = uint, or major type 1 = nint).
    static func readInt64(from buf: inout ByteBuffer) throws -> Int64 {
        let initial = try readByte(from: &buf)
        let major = initial >> 5
        let n = try readAdditionalInfo(initial & 0x1F, from: &buf)
        guard major == majorUInt || major == majorNInt else {
            throw CBORError.typeMismatch(expected: "integer", got: initial)
        }
        guard let magnitude = Int64(exactly: n) else {
            throw CBORError.integerOutOfRange(value: n, bits: Int64.bitWidth)
        }
        return major == majorUInt ? magnitude : -1 - magnitude
    }

    /// Read a boolean simple value (0xF4 = false, 0xF5 = true).
    static func readBool(from buf: inout ByteBuffer) throws -> Bool {
        let b = try readByte(from: &buf)
        switch b {
        case 0xF4: return false
        case 0xF5: return true
        default: throw CBORError.typeMismatch(expected: "bool", got: b)
        }
    }

    // MARK: - Capture a complete CBOR value as a buffer slice

    /// Read exactly one complete CBOR value (of any type, including nested
    /// arrays/maps) and return it as a `ByteBuffer` slice.
    ///
    /// Uses a probe copy to measure the value's byte length without consuming
    /// the original buffer prematurely, then advances the reader by that length.
    ///
    /// Used by `RawResult.decodeUTxOs()` to extract individual map keys and
    /// values before passing them to SwiftCardanoCore's `fromCBOR(data:)`.
    static func readValueBuffer(
        from buf: inout ByteBuffer, maxDepth: Int = maxNestingDepth
    ) throws -> ByteBuffer {
        var probe = buf
        try skipValue(in: &probe, maxDepth: maxDepth)
        let length = probe.readerIndex - buf.readerIndex
        guard let slice = buf.readSlice(length: length) else {
            throw CBORError.truncated
        }
        return slice
    }

    // MARK: - Skip a complete CBOR value

    /// An array, map or tag that `skipValue` has entered and not finished.
    private struct OpenContainer {
        /// Items still to read, or `nil` if a break byte ends the container.
        var remaining: UInt64?
        var isMap = false
        /// In an indefinite-length map: a key was read, and its value was not.
        var awaitsValue = false
    }

    /// Advance `buf.readerIndex` past exactly one CBOR value (any type, including
    /// nested arrays, maps and tags). Supports indefinite-length encoding.
    ///
    /// The open containers are kept in a list and not on the call stack, so nested
    /// input cannot overflow the stack.
    ///
    /// - Throws: `CBORError.nestingTooDeep` if arrays, maps and tags nest deeper
    ///   than `maxDepth`.
    static func skipValue(in buf: inout ByteBuffer, maxDepth: Int = maxNestingDepth) throws {
        var open: [OpenContainer] = []

        func enter(_ container: OpenContainer) throws {
            guard open.count < maxDepth else { throw CBORError.nestingTooDeep(limit: maxDepth) }
            open.append(container)
        }

        while true {
            let initial = try readByte(from: &buf)
            let major = initial >> 5
            let info = initial & 0x1F

            if initial == breakByte {
                guard let innermost = open.last, innermost.remaining == nil,
                    !innermost.awaitsValue
                else {
                    throw CBORError.typeMismatch(expected: "value", got: initial)
                }
                open.removeLast()
            } else {
                switch major {
                case majorByteString, majorTextString:
                    if info == 31 {
                        while true {
                            let next = try readByte(from: &buf)
                            if next == breakByte { break }
                            guard (next >> 5) == major else {
                                throw CBORError.typeMismatch(expected: "string chunk", got: next)
                            }
                            _ = try readStringContent(next & 0x1F, from: &buf)
                        }
                    } else {
                        _ = try readStringContent(info, from: &buf)
                    }

                case majorArray, majorMap:
                    let isMap = major == majorMap
                    if info == 31 {
                        try enter(OpenContainer(remaining: nil, isMap: isMap))
                        continue
                    }
                    let count = UInt64(try readLength(info, from: &buf))
                    if count > 0 {
                        // `count` is at most `Int.max`, so doubling it fits.
                        try enter(OpenContainer(remaining: isMap ? count * 2 : count, isMap: isMap))
                        continue
                    }

                case majorTag:
                    _ = try readAdditionalInfo(info, from: &buf)
                    try enter(OpenContainer(remaining: 1))
                    continue

                default:
                    // Integers, simple values and floats end with their argument. It
                    // is a value and not a length, so any 64-bit number is right.
                    _ = try readAdditionalInfo(info, from: &buf)
                }
            }

            // One value is complete. It can be the last one of the containers around it.
            while let innermost = open.last {
                guard let remaining = innermost.remaining else {
                    if innermost.isMap { open[open.count - 1].awaitsValue.toggle() }
                    break
                }
                if remaining > 1 {
                    open[open.count - 1].remaining = remaining - 1
                    break
                }
                open.removeLast()
            }
            if open.isEmpty { return }
        }
    }

    // MARK: - Private internals

    private static func readByte(from buf: inout ByteBuffer) throws -> UInt8 {
        guard let b = buf.readInteger(as: UInt8.self) else { throw CBORError.truncated }
        return b
    }

    /// Read the length or count given by `info`.
    ///
    /// A length can be larger than the bytes received so far, because a message is
    /// split over segments. One that does not fit in `Int` can never be satisfied.
    private static func readLength(_ info: UInt8, from buf: inout ByteBuffer) throws -> Int {
        let value = try readAdditionalInfo(info, from: &buf)
        guard let length = Int(exactly: value) else { throw CBORError.lengthOutOfRange(value) }
        return length
    }

    private static func readAdditionalInfo(_ info: UInt8, from buf: inout ByteBuffer) throws
        -> UInt64
    {
        switch info {
        case 0...23: return UInt64(info)
        case 24:
            guard let v = buf.readInteger(as: UInt8.self) else { throw CBORError.truncated }
            return UInt64(v)
        case 25:
            guard let v = buf.readInteger(endianness: .big, as: UInt16.self) else {
                throw CBORError.truncated
            }
            return UInt64(v)
        case 26:
            guard let v = buf.readInteger(endianness: .big, as: UInt32.self) else {
                throw CBORError.truncated
            }
            return UInt64(v)
        case 27:
            guard let v = buf.readInteger(endianness: .big, as: UInt64.self) else {
                throw CBORError.truncated
            }
            return v
        default:
            throw CBORError.unsupportedAdditionalInfo(info)
        }
    }

    private static func writeHead(major: UInt8, info: UInt64, into buf: inout ByteBuffer) {
        let prefix = major << 5
        if info <= 23 {
            buf.writeInteger(prefix | UInt8(info))
        } else if info <= 0xFF {
            buf.writeInteger(prefix | 24)
            buf.writeInteger(UInt8(info))
        } else if info <= 0xFFFF {
            buf.writeInteger(prefix | 25)
            buf.writeInteger(UInt16(info), endianness: .big)
        } else if info <= 0xFFFF_FFFF {
            buf.writeInteger(prefix | 26)
            buf.writeInteger(UInt32(info), endianness: .big)
        } else {
            buf.writeInteger(prefix | 27)
            buf.writeInteger(info, endianness: .big)
        }
    }
}

// MARK: - Errors

enum CBORError: Error, Sendable, Equatable {
    /// The buffer ends before the value does. The protocol driver waits for more
    /// bytes on this error, so throw it only when more bytes can help.
    case truncated
    case typeMismatch(expected: String, got: UInt8)
    case unsupportedAdditionalInfo(UInt8)
    /// A string length or an item count that no buffer can hold.
    case lengthOutOfRange(UInt64)
    /// An integer that does not fit in the field it was read for.
    case integerOutOfRange(value: UInt64, bits: Int)
    /// Arrays, maps and tags nest deeper than the reader follows.
    case nestingTooDeep(limit: Int)
    /// A text string that is not UTF-8.
    case invalidUTF8
    /// A complete byte string holds a value whose end is missing. More bytes from the
    /// peer cannot complete it, unlike `truncated`.
    case incompleteEmbeddedValue
    /// A tag other than the one the format has at this place.
    case unexpectedTag(UInt64)
}
