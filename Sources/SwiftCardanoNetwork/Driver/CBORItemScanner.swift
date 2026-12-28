import NIOCore

/// Finds the end of the first CBOR item in a buffer that grows segment by segment.
///
/// The scanner remembers how far it got, so each byte is looked at once however
/// many segments a message arrives in. Running a codec again from the first
/// byte after every segment would cost (segments × bytes held), which a remote
/// peer can make very large with small segments.
///
/// It only measures: it keeps no values and allocates nothing for a declared
/// length or count. Nesting is walked with an explicit, limited stack.
struct CBORItemScanner: Sendable {

    /// A container whose end has not been seen yet.
    private enum Frame {
        /// A definite container with this many items left, the current one included.
        case items(UInt64)
        case indefiniteArray
        case indefiniteMap(expectsValue: Bool)
        /// An indefinite string, made of definite chunks of the same major type.
        case chunks(major: UInt8)
    }

    /// As deep as the codecs follow, so that they decide what is too deep.
    static let maxDepth = CBORLite.maxNestingDepth

    private var open: [Frame] = []
    /// Bytes from the start of the item that were already examined.
    private var offset = 0
    /// Bytes of the current string that are still to be passed over.
    private var stringBytesLeft: UInt64 = 0
    private var isComplete = false

    /// The item is at least this long, as far as it was read.
    var minimumLength: UInt64 {
        let (sum, overflow) = UInt64(offset).addingReportingOverflow(stringBytesLeft)
        return overflow ? .max : sum
    }

    /// Continue scanning `buffer`, whose reader index must be at the start of
    /// the item, and which may only have grown since the last call.
    ///
    /// - Returns: The length of the item in bytes, or `nil` if it is unfinished.
    /// - Throws: `CBORError` if the bytes cannot be the start of a CBOR item.
    mutating func scan(_ buffer: ByteBuffer) throws -> Int? {
        while !isComplete {
            if stringBytesLeft > 0 {
                let available = UInt64(max(buffer.readableBytes - offset, 0))
                let step = min(available, stringBytesLeft)
                offset += Int(step)
                stringBytesLeft -= step
                guard stringBytesLeft == 0 else { return nil }
                closeItem()
                continue
            }
            guard let head = try readHead(in: buffer) else { return nil }
            offset += head.length
            try accept(head)
        }
        return offset
    }

    // MARK: - Heads

    private struct Head {
        let major: UInt8
        /// `nil` for additional information 31 (indefinite length or break).
        let argument: UInt64?
        let length: Int
    }

    private func readHead(in buffer: ByteBuffer) throws -> Head? {
        let start = buffer.readerIndex + offset
        guard buffer.readableBytes > offset,
            let initial = buffer.getInteger(at: start, as: UInt8.self)
        else { return nil }

        let major = initial >> 5
        let size: Int
        switch initial & 0x1F {
        case let info where info < 24:
            return Head(major: major, argument: UInt64(info), length: 1)
        case 24: size = 1
        case 25: size = 2
        case 26: size = 4
        case 27: size = 8
        case 31: return Head(major: major, argument: nil, length: 1)
        default: throw CBORError.typeMismatch(expected: "value", got: initial)
        }
        guard buffer.readableBytes - offset > size else { return nil }
        var argument: UInt64 = 0
        for index in 1...size {
            guard let byte = buffer.getInteger(at: start + index, as: UInt8.self) else { return nil }
            argument = argument << 8 | UInt64(byte)
        }
        return Head(major: major, argument: argument, length: 1 + size)
    }

    private mutating func accept(_ head: Head) throws {
        // Inside an indefinite string only definite chunks and the break are allowed.
        if case .chunks(let major)? = open.last, head.major != 7 || head.argument != nil {
            guard head.major == major, let length = head.argument else {
                throw CBORError.typeMismatch(expected: "value", got: head.major << 5)
            }
            stringBytesLeft = try checked(length)
            return
        }

        switch (head.major, head.argument) {
        case (0, .some), (1, .some), (7, .some):
            closeItem()
        case (2, let length?), (3, let length?):
            stringBytesLeft = try checked(length)
            if length == 0 { closeItem() }
        case (2, nil), (3, nil):
            try enter(.chunks(major: head.major))
        case (4, let count?):
            if count == 0 { closeItem() } else { try enter(.items(count)) }
        case (4, nil):
            try enter(.indefiniteArray)
        case (5, let count?):
            let (items, overflow) = count.multipliedReportingOverflow(by: 2)
            guard !overflow else { throw CBORError.lengthOutOfRange(count) }
            if items == 0 { closeItem() } else { try enter(.items(items)) }
        case (5, nil):
            try enter(.indefiniteMap(expectsValue: false))
        case (6, .some):
            break  // The tagged value follows and stands for the whole item.
        case (7, nil):
            switch open.last {
            case .indefiniteArray, .indefiniteMap(expectsValue: false), .chunks:
                open.removeLast()
                closeItem()
            default:
                throw CBORError.typeMismatch(expected: "value", got: 0xFF)
            }
        default:
            throw CBORError.typeMismatch(expected: "value", got: head.major << 5 | 31)
        }
    }

    /// A string that no buffer can hold will never be complete.
    private func checked(_ length: UInt64) throws -> UInt64 {
        guard Int(exactly: length) != nil else { throw CBORError.lengthOutOfRange(length) }
        return length
    }

    // MARK: - Containers

    private mutating func enter(_ frame: Frame) throws {
        // The last item of a container ends together with the container, so the
        // outer frame is not needed any more.
        while case .items(1)? = open.last { open.removeLast() }
        guard open.count < Self.maxDepth else { throw CBORError.nestingTooDeep(limit: Self.maxDepth) }
        open.append(frame)
    }

    /// An item ended: count it in its container, which may end that as well.
    private mutating func closeItem() {
        while let last = open.last {
            switch last {
            case .items(let left) where left > 1:
                open[open.count - 1] = .items(left - 1)
                return
            case .items:
                open.removeLast()
            case .indefiniteArray, .chunks:
                return
            case .indefiniteMap(let expectsValue):
                open[open.count - 1] = .indefiniteMap(expectsValue: !expectsValue)
                return
            }
        }
        isComplete = true
    }
}
