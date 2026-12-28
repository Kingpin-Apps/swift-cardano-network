import NIOCore

/// Minimal CBOR-based codec for the Handshake mini-protocol.
///
/// The Handshake payload is a tagged CBOR array:
/// - `ProposeVersions`: `[0, {version: versionData, ...}]`
/// - `AcceptVersion`:   `[1, version, versionData]`
/// - `Refuse`:          `[2, refuseReason]`
/// - `QueryReply`:      `[3, {version: versionData, ...}]` (see `HandshakeQueryCodec`)
///
/// `versionData` for NtN is `[networkMagic, initiatorOnly, peerSharing, query]`
/// (v11+ adds `peerSharing`, v13+ adds `query`), with a fifth `perasSupport`
/// bool from v16. For NtC it is `[networkMagic, query]` from v15 and a bare
/// `networkMagic` before that.
///
/// This codec implements a hand-rolled CBOR subset sufficient for the Handshake.
/// When swift-cardano-core is integrated it should replace this implementation.
public struct HandshakeCodec: ProtocolCodec, Sendable {
    public typealias Message = HandshakeMessage

    public enum Mode: Sendable { case nodeToNode, nodeToClient }

    private let mode: Mode

    public init(mode: Mode) {
        self.mode = mode
    }

    // MARK: - Encode

    public func encode(_ message: HandshakeMessage, allocator: ByteBufferAllocator) throws -> ByteBuffer {
        var buf = allocator.buffer(capacity: 256)
        switch message {
        case .proposeVersions(let versions):
            // [0, {version: versionData, ...}]
            writeHandshakeVersionTable(tag: 0, versions.mapValues { ($0, nil) }, into: &buf)

        case .acceptVersion(let version, let vd):
            // [1, version, versionData]
            writeCBORArrayHeader(count: 3, into: &buf)
            writeCBORUInt(1, into: &buf)
            writeCBORUInt(UInt64(version), into: &buf)
            writeHandshakeVersionData(vd, version: version, into: &buf)

        case .refuse(let reason):
            // [2, refuseReason]
            writeCBORArrayHeader(count: 2, into: &buf)
            writeCBORUInt(2, into: &buf)
            writeHandshakeRefuseReason(reason, into: &buf)
        }
        return buf
    }

    // MARK: - Decode

    public func decode(_ buffer: inout ByteBuffer) throws -> HandshakeMessage {
        var buf = buffer
        defer { buffer = buf }
        // Outer array header [tag, ...]
        let outerLen = try readCBORArrayHeader(from: &buf)
        guard outerLen >= 2 else { throw HandshakeError.malformedMessage }

        let tag = try readCBORUInt(from: &buf)
        switch tag {
        case 0:
            let table = try readHandshakeVersionTable(from: &buf, mode: mode)
            return .proposeVersions(table.reduce(into: [:]) { $0[$1.version] = $1.versionData })

        case 1:
            let version = try readCBORUInt(as: UInt16.self, from: &buf)
            let (vd, _) = try readHandshakeVersionData(from: &buf, mode: mode)
            return .acceptVersion(version, vd)

        case 2:
            let reason = try readHandshakeRefuseReason(from: &buf)
            return .refuse(reason)

        case 3:
            // msgQueryReply — server sends back its full supported-version table.
            // Not a valid response to a normal proposal; `HandshakeQueryCodec`
            // decodes it for `HandshakeClient.queryVersions(networkMagic:)`.
            throw HandshakeError.queryReplyReceived

        default:
            throw HandshakeError.unknownMessageTag(tag)
        }
    }
}

// MARK: - Query codec

/// The messages of a handshake run in query mode.
///
/// Kept separate from the public `HandshakeMessage` so that adding the query
/// reply does not change that enum.
enum HandshakeQueryMessage: Sendable {
    case proposeVersions([UInt16: HandshakeVersionData])
    case acceptVersion(UInt16, HandshakeVersionData, perasSupport: Bool?)
    case refuse(RefuseReason)
    case queryReply([QueriedVersion])
}

/// Codec for a handshake proposed with `query = true`. A node that honours the
/// query answers with `msgQueryReply` (tag 3) carrying its own version table.
struct HandshakeQueryCodec: ProtocolCodec, Sendable {
    typealias Message = HandshakeQueryMessage

    let mode: HandshakeCodec.Mode

    func encode(_ message: HandshakeQueryMessage, allocator: ByteBufferAllocator) throws -> ByteBuffer {
        var buf = allocator.buffer(capacity: 256)
        switch message {
        case .proposeVersions(let versions):
            writeHandshakeVersionTable(tag: 0, versions.mapValues { ($0, nil) }, into: &buf)
        case .acceptVersion(let version, let vd, let peras):
            writeCBORArrayHeader(count: 3, into: &buf)
            writeCBORUInt(1, into: &buf)
            writeCBORUInt(UInt64(version), into: &buf)
            writeHandshakeVersionData(vd, version: version, perasSupport: peras, into: &buf)
        case .refuse(let reason):
            writeCBORArrayHeader(count: 2, into: &buf)
            writeCBORUInt(2, into: &buf)
            writeHandshakeRefuseReason(reason, into: &buf)
        case .queryReply(let versions):
            let table = versions.reduce(into: [UInt16: (HandshakeVersionData, Bool?)]()) {
                $0[$1.version] = ($1.versionData, $1.perasSupport)
            }
            writeHandshakeVersionTable(tag: 3, table, into: &buf)
        }
        return buf
    }

    func decode(_ buffer: inout ByteBuffer) throws -> HandshakeQueryMessage {
        var buf = buffer
        defer { buffer = buf }
        let outerLen = try readCBORArrayHeader(from: &buf)
        guard outerLen >= 2 else { throw HandshakeError.malformedMessage }

        let tag = try readCBORUInt(from: &buf)
        switch tag {
        case 0:
            let table = try readHandshakeVersionTable(from: &buf, mode: mode)
            return .proposeVersions(table.reduce(into: [:]) { $0[$1.version] = $1.versionData })
        case 1:
            let version = try readCBORUInt(as: UInt16.self, from: &buf)
            let (vd, peras) = try readHandshakeVersionData(from: &buf, mode: mode)
            return .acceptVersion(version, vd, perasSupport: peras)
        case 2:
            return .refuse(try readHandshakeRefuseReason(from: &buf))
        case 3:
            return .queryReply(try readHandshakeVersionTable(from: &buf, mode: mode))
        default:
            throw HandshakeError.unknownMessageTag(tag)
        }
    }
}

// MARK: - Version data

/// NtC wire versions before v15 carry a bare network magic instead of `[magic, query]`.
private func ntcUsesBareMagic(_ version: UInt16) -> Bool {
    version < NodeToClientVersion.v15
}

/// Write `[tag, {version: versionData, ...}]`, keys in ascending order.
///
/// CBOR canonical (RFC 8949 §4.2.1) requires map keys in ascending bytewise
/// order; the cardano-node handshake decoder enforces this when more than one
/// version is listed.
private func writeHandshakeVersionTable(
    tag: UInt64,
    _ versions: [UInt16: (HandshakeVersionData, Bool?)],
    into buf: inout ByteBuffer
) {
    writeCBORArrayHeader(count: 2, into: &buf)
    writeCBORUInt(tag, into: &buf)
    writeCBORMapHeader(count: versions.count, into: &buf)
    for (version, entry) in versions.sorted(by: { $0.key < $1.key }) {
        writeCBORUInt(UInt64(version), into: &buf)
        writeHandshakeVersionData(entry.0, version: version, perasSupport: entry.1, into: &buf)
    }
}

/// Read a version table, sorted by version, highest first.
private func readHandshakeVersionTable(
    from buf: inout ByteBuffer,
    mode: HandshakeCodec.Mode
) throws -> [QueriedVersion] {
    let mapLen = try readCBORMapHeader(from: &buf)
    var versions: [QueriedVersion] = []
    for _ in 0..<mapLen {
        let version = try readCBORUInt(as: UInt16.self, from: &buf)
        let (vd, peras) = try readHandshakeVersionData(from: &buf, mode: mode)
        versions.append(QueriedVersion(version: version, versionData: vd, perasSupport: peras))
    }
    return versions.sorted { $0.version > $1.version }
}

/// Write the version data for `version`.
///
/// NtN fields are positional, so a later field forces the earlier optional
/// ones to be written (defaulting to disabled). From v16 the `perasSupport`
/// bool is always written, defaulting to `false`.
private func writeHandshakeVersionData(
    _ vd: HandshakeVersionData,
    version: UInt16,
    perasSupport: Bool? = nil,
    into buf: inout ByteBuffer
) {
    switch vd {
    case .nodeToNode(let magic, let initiatorOnly, let peerSharing, let query):
        let peras: Bool? = version >= NodeToNodeVersion.v16 ? (perasSupport ?? false) : nil
        let count = peras != nil ? 5 : query != nil ? 4 : peerSharing != nil ? 3 : 2
        writeCBORArrayHeader(count: count, into: &buf)
        writeCBORUInt(UInt64(magic), into: &buf)
        writeCBORBool(initiatorOnly, into: &buf)
        if count >= 3 { writeCBORUInt(UInt64(peerSharing ?? 0), into: &buf) }
        if count >= 4 { writeCBORBool(query ?? false, into: &buf) }
        if let peras { writeCBORBool(peras, into: &buf) }
    case .nodeToClient(let magic, let query):
        if ntcUsesBareMagic(version) {
            writeCBORUInt(UInt64(magic), into: &buf)
        } else {
            writeCBORArrayHeader(count: 2, into: &buf)
            writeCBORUInt(UInt64(magic), into: &buf)
            writeCBORBool(query, into: &buf)
        }
    }
}

/// Read one version-data entry. Returns the v16 `perasSupport` flag separately
/// (nil when absent) and skips any fields newer than this library knows, so a
/// longer entry never shifts the entries after it in a version table.
private func readHandshakeVersionData(
    from buf: inout ByteBuffer,
    mode: HandshakeCodec.Mode
) throws -> (HandshakeVersionData, perasSupport: Bool?) {
    switch mode {
    case .nodeToNode:
        let count = try readCBORArrayHeader(from: &buf)
        guard count >= 2 else { throw HandshakeError.malformedVersionData }
        let magic = try readCBORUInt(as: UInt32.self, from: &buf)
        let initiatorOnly = try readCBORBool(from: &buf)
        let peerSharing: UInt8? = count >= 3 ? try readCBORUInt(as: UInt8.self, from: &buf) : nil
        let query: Bool? = count >= 4 ? try readCBORBool(from: &buf) : nil
        let peras: Bool? = count >= 5 ? try readCBORBool(from: &buf) : nil
        for _ in 5..<max(count, 5) { try skipCBORItem(from: &buf) }
        let vd = HandshakeVersionData.nodeToNode(
            networkMagic: magic, initiatorOnly: initiatorOnly, peerSharing: peerSharing, query: query
        )
        return (vd, peras)
    case .nodeToClient:
        if peekIsCBORArray(buf) {
            let count = try readCBORArrayHeader(from: &buf)
            guard count >= 1 else { throw HandshakeError.malformedVersionData }
            let magic = try readCBORUInt(as: UInt32.self, from: &buf)
            let query = count >= 2 ? try readCBORBool(from: &buf) : false
            for _ in 2..<max(count, 2) { try skipCBORItem(from: &buf) }
            return (.nodeToClient(networkMagic: magic, query: query), nil)
        } else {
            let magic = try readCBORUInt(as: UInt32.self, from: &buf)
            return (.nodeToClient(networkMagic: magic, query: false), nil)
        }
    }
}

// MARK: - Refuse reason

private func writeHandshakeRefuseReason(_ reason: RefuseReason, into buf: inout ByteBuffer) {
    switch reason {
    case .versionMismatch(let versions):
        writeCBORArrayHeader(count: 2, into: &buf)
        writeCBORUInt(0, into: &buf)
        writeCBORArrayHeader(count: versions.count, into: &buf)
        versions.forEach { writeCBORUInt(UInt64($0), into: &buf) }
    case .handshakeDecodeError(let v, let msg):
        writeCBORArrayHeader(count: 3, into: &buf)
        writeCBORUInt(1, into: &buf)
        writeCBORUInt(UInt64(v), into: &buf)
        writeCBORText(msg, into: &buf)
    case .refused(let v, let msg):
        writeCBORArrayHeader(count: 3, into: &buf)
        writeCBORUInt(2, into: &buf)
        writeCBORUInt(UInt64(v), into: &buf)
        writeCBORText(msg, into: &buf)
    }
}

private func readHandshakeRefuseReason(from buf: inout ByteBuffer) throws -> RefuseReason {
    let count = try readCBORArrayHeader(from: &buf)
    let tag = try readCBORUInt(from: &buf)
    switch tag {
    case 0:
        let n = count > 1 ? try readCBORArrayHeader(from: &buf) : 0
        var versions: [UInt16] = []
        for _ in 0..<n { versions.append(try readCBORUInt(as: UInt16.self, from: &buf)) }
        return .versionMismatch(versions)
    case 1:
        guard count == 3 else { throw HandshakeError.malformedMessage }
        let v = try readCBORUInt(as: UInt16.self, from: &buf)
        let msg = try readCBORText(from: &buf)
        return .handshakeDecodeError(v, msg)
    case 2:
        guard count == 3 else { throw HandshakeError.malformedMessage }
        let v = try readCBORUInt(as: UInt16.self, from: &buf)
        let msg = try readCBORText(from: &buf)
        return .refused(v, msg)
    default:
        throw HandshakeError.unknownRefuseTag(tag)
    }
}

// MARK: - Minimal CBOR primitives

// These are used only by the handshake codecs. Replace with swift-cardano-core when available.

/// Write a CBOR head: major type `major` with argument `value`, in the shortest form.
private func writeCBORHead(major: UInt8, _ value: UInt64, into buf: inout ByteBuffer) {
    let mt = major << 5
    if value <= 23 {
        buf.writeInteger(mt | UInt8(value))
    } else if value <= 0xFF {
        buf.writeInteger(mt | 24)
        buf.writeInteger(UInt8(value))
    } else if value <= 0xFFFF {
        buf.writeInteger(mt | 25)
        buf.writeInteger(UInt16(value), endianness: .big)
    } else if value <= 0xFFFF_FFFF {
        buf.writeInteger(mt | 26)
        buf.writeInteger(UInt32(value), endianness: .big)
    } else {
        buf.writeInteger(mt | 27)
        buf.writeInteger(value, endianness: .big)
    }
}

private func writeCBORUInt(_ v: UInt64, into buf: inout ByteBuffer) {
    writeCBORHead(major: 0, v, into: &buf)
}

private func writeCBORArrayHeader(count: Int, into buf: inout ByteBuffer) {
    writeCBORHead(major: 4, UInt64(count), into: &buf)
}

private func writeCBORMapHeader(count: Int, into buf: inout ByteBuffer) {
    writeCBORHead(major: 5, UInt64(count), into: &buf)
}

private func writeCBORBool(_ v: Bool, into buf: inout ByteBuffer) {
    buf.writeInteger(v ? UInt8(0xF5) : UInt8(0xF4))
}

private func writeCBORText(_ s: String, into buf: inout ByteBuffer) {
    let bytes = Array(s.utf8)
    writeCBORHead(major: 3, UInt64(bytes.count), into: &buf)
    buf.writeBytes(bytes)
}

// MARK: - Decode helpers

// Input that ends too early throws `CBORError.truncated`, on which the protocol driver
// waits for the next mux segment. `HandshakeError.malformedMessage` means that no
// further bytes can make the message valid.

/// Returns true if the next byte is a CBOR array header (major type 4) without consuming it.
private func peekIsCBORArray(_ buf: ByteBuffer) -> Bool {
    guard let b = buf.getInteger(at: buf.readerIndex, as: UInt8.self) else { return false }
    return (b >> 5) == 4
}

private func readCBORByte(from buf: inout ByteBuffer) throws -> UInt8 {
    guard let b = buf.readInteger(as: UInt8.self) else { throw CBORError.truncated }
    return b
}

/// Read a CBOR head, returning its major type and argument. Indefinite
/// lengths (additional info 31) are rejected; the handshake never uses them.
private func readCBORHead(from buf: inout ByteBuffer) throws -> (major: UInt8, value: UInt64) {
    let initial = try readCBORByte(from: &buf)
    let major = initial >> 5
    let info = initial & 0x1F
    switch info {
    case 0...23:
        return (major, UInt64(info))
    case 24:
        guard let v = buf.readInteger(as: UInt8.self) else { throw CBORError.truncated }
        return (major, UInt64(v))
    case 25:
        guard let v = buf.readInteger(endianness: .big, as: UInt16.self) else { throw CBORError.truncated }
        return (major, UInt64(v))
    case 26:
        guard let v = buf.readInteger(endianness: .big, as: UInt32.self) else { throw CBORError.truncated }
        return (major, UInt64(v))
    case 27:
        guard let v = buf.readInteger(endianness: .big, as: UInt64.self) else { throw CBORError.truncated }
        return (major, v)
    default:
        throw HandshakeError.malformedMessage
    }
}

/// Read a head of `major` type and return its argument as a length or count.
private func readCBORLength(major: UInt8, from buf: inout ByteBuffer) throws -> Int {
    let head = try readCBORHead(from: &buf)
    guard head.major == major, head.value <= UInt64(Int32.max) else { throw HandshakeError.malformedMessage }
    return Int(head.value)
}

private func readCBORUInt(from buf: inout ByteBuffer) throws -> UInt64 {
    let head = try readCBORHead(from: &buf)
    guard head.major == 0 else { throw HandshakeError.malformedMessage }
    return head.value
}

/// Read an unsigned integer that has to fit in `T`.
private func readCBORUInt<T: FixedWidthInteger & UnsignedInteger>(
    as type: T.Type, from buf: inout ByteBuffer
) throws -> T {
    guard let value = T(exactly: try readCBORUInt(from: &buf)) else {
        throw HandshakeError.malformedMessage
    }
    return value
}

private func readCBORArrayHeader(from buf: inout ByteBuffer) throws -> Int {
    try readCBORLength(major: 4, from: &buf)
}

private func readCBORMapHeader(from buf: inout ByteBuffer) throws -> Int {
    try readCBORLength(major: 5, from: &buf)
}

private func readCBORBool(from buf: inout ByteBuffer) throws -> Bool {
    let b = try readCBORByte(from: &buf)
    switch b {
    case 0xF4: return false
    case 0xF5: return true
    default: throw HandshakeError.malformedMessage
    }
}

private func readCBORText(from buf: inout ByteBuffer) throws -> String {
    let length = try readCBORLength(major: 3, from: &buf)
    guard let bytes = buf.readBytes(length: length) else { throw CBORError.truncated }
    return String(bytes: bytes, encoding: .utf8) ?? ""
}

/// Skip one complete CBOR data item of any type.
private func skipCBORItem(from buf: inout ByteBuffer, depth: Int = 0) throws {
    guard depth < 64 else { throw HandshakeError.malformedMessage }
    let head = try readCBORHead(from: &buf)
    switch head.major {
    case 0, 1, 7:
        // Integers, simple values and floats keep their value in the head.
        break
    case 2, 3:
        guard head.value <= UInt64(Int32.max) else { throw HandshakeError.malformedMessage }
        guard buf.readableBytes >= Int(head.value) else { throw CBORError.truncated }
        buf.moveReaderIndex(forwardBy: Int(head.value))
    case 4:
        for _ in 0..<head.value { try skipCBORItem(from: &buf, depth: depth + 1) }
    case 5:
        for _ in 0..<head.value {
            try skipCBORItem(from: &buf, depth: depth + 1)
            try skipCBORItem(from: &buf, depth: depth + 1)
        }
    case 6:
        try skipCBORItem(from: &buf, depth: depth + 1)
    default:
        throw HandshakeError.malformedMessage
    }
}

// MARK: - Errors

public enum HandshakeError: Error, Sendable {
    case malformedMessage
    case malformedVersionData
    case unknownMessageTag(UInt64)
    case unknownRefuseTag(UInt64)
    case refused(RefuseReason)
    /// Server sent msgQueryReply (tag 3) in answer to a normal proposal.
    /// Use `HandshakeClient.queryVersions(networkMagic:)` to ask for the table.
    case queryReplyReceived
    /// The remote accepted a version that was not proposed.
    case versionNotProposed(UInt16)
    /// The remote accepted a version for another network.
    case networkMagicMismatch(expected: UInt32, received: UInt32)
}
