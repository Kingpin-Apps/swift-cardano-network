## 2.0.1 (2027-01-01)

### Fix

- **deps**: require swift-cardano-core 0.13.1

## 2.0.0 (2026-12-28)

### BREAKING CHANGE

- NextEpochChange has the ledger's cases, and
HotCredentialStatus.resigned holds an optional anchor instead of a credential.
- TxIdWithSize needs the era, and TxSubmission2Message carries
EraTxId and EraTx.

### Fix

- bound abandoned batches of small blocks, and keep each probe's own time limit
- keep honest peers connected when this side is busy or asks for less
- keep the connection open when a mempool acquire was not sent
- pass on raw blocks of eras after Conway
- read the epoch state of cardano-node 11.2 and later
- refuse a Byron block whose body is not the one in its header
- do not ban governor peers for lost connections, and bound their events
- make bans, failures and stale commands of governor peers take effect
- keep one slow peer from blocking the governor's interface
- read ledger state answers in the ledger's shapes, or throw
- convert the tag of a full block to its era
- read mempool transactions with their era and always give the snapshot back
- read and write shared IPv4 addresses in the node's byte order
- wait for the rest of a handshake message that is cut by the mux
- speak TxSubmission2 as the reference node does
- check fetched blocks, chain events and state query answers against the request
- read every CBOR length, integer and nesting level without a trap
- bound and order the exchanges of every protocol client
- append log lines safely and apply the logging and metrics settings

## 1.3.2 (2026-11-07)

## 1.3.1 (2026-11-06)

## 1.3.0 (2026-10-19)

### Feat

- **client**: public connection initializers for step-by-step connect and handshake

## 1.2.2 (2026-10-19)

### Fix

- clear DocC and test build warnings

## 1.2.1 (2026-10-19)

## 1.2.0 (2026-10-19)

### Feat

- **keepalive**: add one-shot keepAlive() and close the connection when probes fail
- **handshake**: propose NtN v15, add version query and v16 Peras decoding

### Fix

- deprecate unused reconnect settings and add Point slot and hash hex
- **logging**: log to stderr by default and keep the host app's logging config

## 1.1.1 (2026-05-28)

## 1.1.0 (2026-05-26)

## 1.0.10 (2026-05-15)

### Fix

- improve swift version compatibility

## 1.0.9 (2026-05-11)

### Fix

- update core

## 1.0.8 (2026-05-11)

### Fix

- improve platform compatibility

## 1.0.7 (2026-04-30)

### Fix

- use PoolOperator

## 1.0.6 (2026-04-30)

### Fix

- update documentation to reflect changes in EraBlock and EraHeader usage

## 1.0.5 (2026-04-30)

### Fix

- Add unit tests for CurrentEpochState, DebugLedgerState, and ChainDepState models

## 1.0.4 (2026-04-28)

### Fix

- check for node before running
- require swift-log >= 1.7.0 for LogEvent, FileLogHandler and SystemLogHandler

## 1.0.3 (2026-04-27)

### Fix

- add OutboundGovernor and PeerSharing

## 1.0.2 (2026-04-26)

### Fix

- add documentation

## 1.0.1 (2026-04-26)

### Fix

- fix tests

## 1.0.0 (2026-04-26)

### Feat

- **config**: bump default ntcVersions to NodeToClientVersion.allKnown
- **mock**: add maxNtcVersion to MockNodeConfig and gate handshake reply
- **lsq**: add new queries gated v20/v21/v23
- **lsq**: version-aware encoding for bigLedgerPeerSnapshot SRV form
- **lsq**: version-aware encoding for stakeDistribution and poolDistr
- **lsq**: convert LedgerQuery factories to version-aware functions
- **lsq**: introduce NtcQueryGate with upstream version gating table
- **handshake**: add NodeToClientVersion v22/v23 constants and allKnown helper

### Fix

- improve tx submission error handling
- **lsq**: decode v2 PoolDistr returned by GetPoolDistr2 (NtCv21+)
- **lsq**: decode v2 BigLedgerPeerSnapshot returned by NtCv23 nodes
- **lsq**: handle Maybe-wrapped params in FuturePParams decoder
- **handshake**: emit proposeVersions map keys in CBOR canonical (ascending) order
- Enhance LocalTxMonitor protocol with era-aware transaction handling and typed snapshots

### Refactor

- **lsq**: plumb negotiatedVersion into LocalStateQueryClient

## 0.1.3 (2026-04-25)

### Fix

- Refactor LocalStateQueryClient and related codecs for improved CBOR handling

## 0.1.2 (2026-04-23)

### Fix

- Refactor encoding/decoding in tests to use mutable buffers

## 0.1.1 (2026-04-19)

### Refactor

- update connection methods to use scoped resource management
