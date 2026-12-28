import NIOCore

// MARK: - Version tables

/// NtN protocol version constants (Conway era = 14).
public enum NodeToNodeVersion {
    public static let v7:  UInt16 = 7
    public static let v8:  UInt16 = 8
    public static let v9:  UInt16 = 9
    public static let v10: UInt16 = 10
    public static let v11: UInt16 = 11
    public static let v12: UInt16 = 12
    public static let v13: UInt16 = 13
    public static let v14: UInt16 = 14  // Conway
}

/// NtN protocol versions after Conway.
///
/// v15 adds SRV support and is wire-identical to v14. v16 is experimental and
/// adds a `perasSupport` field to the handshake version data.
extension NodeToNodeVersion {
    public static let v15: UInt16 = 15
    public static let v16: UInt16 = 16

    /// The NtN versions proposed by default, highest first.
    ///
    /// cardano-node has dropped everything before v14, which has been
    /// mandatory on mainnet since the Plomin hard fork (2025-01-29).
    public static let supported: [UInt16] = [v15, v14]
}

/// NtC protocol version constants.
///
/// Wire values include bit 15 (0x8000 = 32768) per spec §3.1.
public enum NodeToClientVersion {
    public static let v9:  UInt16 = 32777   // 32768 + 9
    public static let v14: UInt16 = 32782   // 32768 + 14
    public static let v15: UInt16 = 32783   // 32768 + 15
    public static let v16: UInt16 = 32784   // 32768 + 16  (Conway)
    public static let v17: UInt16 = 32785
    public static let v18: UInt16 = 32786
    public static let v19: UInt16 = 32787
    public static let v20: UInt16 = 32788
    public static let v21: UInt16 = 32789
    public static let v22: UInt16 = 32790   // cardano-node 10.6.0
    public static let v23: UInt16 = 32791   // cardano-node 10.7.0

    /// Every NtC wire version this library knows how to negotiate, highest first.
    ///
    /// Order matches the `ntcVersions` preference order used by `Handshake`.
    public static let allKnown: [UInt16] = [
        v23, v22, v21, v20, v19, v18, v17, v16, v15, v14, v9
    ]
}

// MARK: - Version data

/// The version-specific data payload exchanged during Handshake.
public enum HandshakeVersionData: Sendable {
    /// NtN: `[networkMagic, initiatorOnly, peerSharing (v11+), query (v13+)]`.
    /// The v16 `perasSupport` field is reported separately, on `QueriedVersion`.
    case nodeToNode(networkMagic: UInt32, initiatorOnly: Bool, peerSharing: UInt8?, query: Bool?)
    /// NtC: `[networkMagic, query]` (v15+) or bare `networkMagic` (v9/v14)
    case nodeToClient(networkMagic: UInt32, query: Bool = false)

    /// The network that this data is for.
    public var networkMagic: UInt32 {
        switch self {
        case .nodeToNode(let magic, _, _, _), .nodeToClient(let magic, _): return magic
        }
    }
}

// MARK: - Messages

/// The Handshake mini-protocol message set.
public enum HandshakeMessage: Sendable {
    // Client → Server
    /// Propose a set of supported versions. The server picks the highest it accepts.
    case proposeVersions([UInt16: HandshakeVersionData])

    // Server → Client
    /// The server accepted `version` with the given version data.
    case acceptVersion(UInt16, HandshakeVersionData)
    /// The server refused the handshake.
    case refuse(RefuseReason)
}

/// The reasons a remote node may refuse a Handshake.
public enum RefuseReason: Sendable {
    /// None of the proposed versions are supported. Carries the server's version list.
    case versionMismatch([UInt16])
    /// The server could not decode the version data for `version`.
    case handshakeDecodeError(UInt16, String)
    /// The server explicitly refused `version` with a reason string.
    case refused(UInt16, String)
}

// MARK: - Negotiated result

public struct NegotiatedVersion: Sendable {
    public let version: UInt16
    public let versionData: HandshakeVersionData

    /// Check that the remote accepted something that was proposed to it.
    ///
    /// This finds a remote that is wrong about the protocol or the network. It
    /// does not prove who the remote is.
    ///
    /// - Throws: `HandshakeError.versionNotProposed` or
    ///   `HandshakeError.networkMagicMismatch`.
    func validate(proposed: some Sequence<UInt16>, networkMagic: UInt32) throws {
        guard proposed.contains(version) else {
            throw HandshakeError.versionNotProposed(version)
        }
        guard versionData.networkMagic == networkMagic else {
            throw HandshakeError.networkMagicMismatch(
                expected: networkMagic, received: versionData.networkMagic)
        }
    }
}

// MARK: - Query result

/// One entry of the version table a node sends back when it is asked with
/// `HandshakeClient.queryVersions(networkMagic:)`.
public struct QueriedVersion: Sendable {
    /// The protocol version. NtC values include bit 15, as on the wire.
    public let version: UInt16
    /// The node's version data for `version`.
    public let versionData: HandshakeVersionData
    /// The NtN v16+ `perasSupport` flag. `nil` for earlier versions and for NtC.
    public let perasSupport: Bool?

    public init(version: UInt16, versionData: HandshakeVersionData, perasSupport: Bool? = nil) {
        self.version = version
        self.versionData = versionData
        self.perasSupport = perasSupport
    }
}
