# Checking a node

Measure a relay's round-trip time, read a node's tip, and list the protocol versions it supports — the three things `cardano-cli ping` does.

## Overview

Each check opens one short-lived connection. None of them needs a synced local node or an API key: a relay is reached over Node-to-Node (TCP), and a local node over Node-to-Client (its Unix socket).

| `cardano-cli ping` | SwiftCardanoNetwork |
|---|---|
| `--mode ping` | ``NodeToNodeConnection/keepAlive(timeoutSeconds:)`` on an open NtN connection |
| `--mode tip` | The first event of ``ChainSyncClient/follow(from:)->AsyncThrowingStream<ChainEvent,Error>`` |
| `--mode query` | ``CardanoNode/queryNodeVersions(config:group:)`` or ``CardanoNode/queryClientVersions(config:group:)`` |

A connection that only asks questions should advertise `InitiatorOnly`, so the node does not try to open mini-protocols towards it:

```swift
var config = CardanoNetworkConfiguration.mainnet
config.connection.host = "backbone.cardano.iog.io"
config.connection.port = 3001
config.protocol.initiatorOnly = true
```

The handshake must use the node's network magic. On a mismatch the node refuses with ``RefuseReason/refused(_:_:)``, and its message names the node's own magic.

### Round-trip time

``CardanoNode/connectToNode(config:group:)`` already completes the handshake, so time it to get the connect and handshake cost. Then each ``NodeToNodeConnection/keepAlive(timeoutSeconds:)`` call sends one `MsgKeepAlive` and returns the round trip as a `Duration`:

```swift
// Leave KeepAlive to us instead of the background loop.
config.protocol.keepAliveIntervalSeconds = 0

let connection = try await CardanoNode.connectToNode(config: config)
for _ in 0..<4 {
    let rtt = try await connection.keepAlive(timeoutSeconds: 5)
    print("time=\(rtt)")
}
await connection.close()
```

To report the TCP connect and the handshake separately, or give each its own timeout, do the steps yourself and wrap the result with ``NodeToNodeConnection/init(channel:demux:protocolConfig:negotiatedVersion:startKeepAlive:)``:

```swift
let (channel, demux) = try await TCPTransport(
    config: config.connection, protocolConfig: config.protocol,
    group: MultiThreadedEventLoopGroup.singleton
).connect()                                        // TCP connect
let negotiated = try await HandshakeClient(
    channel: channel, demux: demux, config: config.protocol, mode: .nodeToNode
).negotiate(networkMagic: config.connection.networkMagic)   // handshake
let connection = NodeToNodeConnection(
    channel: channel, demux: demux,
    protocolConfig: config.protocol, negotiatedVersion: negotiated
)
```

A busy relay can accept the TCP connection at once and then take many seconds to answer the handshake, because cardano-node delays new inbound connections once it is past its accepted-connections soft limit. Timing the steps apart tells that apart from a host that is down.

Probes run one at a time, so calling `keepAlive` while the background loop is on is safe. A probe that times out throws ``KeepAliveError/timeout(cookie:elapsedNanoseconds:)``. After that the protocol state is unknown, so later probes on the same connection fail too; open a new connection to carry on.

> Note: When the background loop is on and a probe fails, the connection closes itself, so open streams end with an error instead of waiting on a dead peer.

### Tip

ChainSync with no intersection points starts at origin. The node's first reply is a roll-back to origin that carries its current ``Tip``, which is all you need:

```swift
let tip: Tip = try await CardanoNode.withNode(config: config) { connection in
    let events: AsyncThrowingStream<ChainEvent, Error> = connection.chainSync.follow()
    for try await event in events {
        switch event {
        case .rollBackward(_, let tip), .rollForward(_, let tip):
            return tip
        }
    }
    throw CancellationError()
}
print(tip.point.slot ?? 0, tip.blockNo, tip.point.hashHex ?? "origin")
```

The same works over a socket with ``CardanoNode/withClient(config:group:body:)``.

### Supported versions

A handshake proposed with the `query` flag makes the node answer with its whole version table, then close the connection:

```swift
let versions = try await CardanoNode.queryNodeVersions(config: config)
for v in versions {                       // highest first
    print(v.version, v.versionData, v.perasSupport as Any)
}
```

Each ``QueriedVersion`` carries the node's ``HandshakeVersionData`` for that version. NtN v16 and later add a `perasSupport` flag, reported on ``QueriedVersion/perasSupport``. NtC version numbers keep bit 15 set, as on the wire (`32791` is NtC v23).

``HandshakeClient/queryVersions(networkMagic:)`` does the same on a channel you opened yourself.

## Topics

### Checks

- ``NodeToNodeConnection/keepAlive(timeoutSeconds:)``
- ``CardanoNode/queryNodeVersions(config:group:)``
- ``CardanoNode/queryClientVersions(config:group:)``
- ``HandshakeClient/queryVersions(networkMagic:)``

### Results

- ``QueriedVersion``
- ``Tip``
- ``Point``
- ``KeepAliveError``
- ``KeepAliveUnavailableError``
