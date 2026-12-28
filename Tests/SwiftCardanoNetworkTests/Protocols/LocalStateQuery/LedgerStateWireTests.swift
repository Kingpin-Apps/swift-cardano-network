import Foundation
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoNetwork

// The answers here are written by hand from the encoders of the public cardano-ledger
// source, not with this library's own encoders.

// MARK: - Building blocks

private func hash28(_ byte: String) -> String { "581c" + String(repeating: byte, count: 28) }
private func hash32(_ byte: String) -> String { "5820" + String(repeating: byte, count: 32) }

/// A key hash credential.
private func credential(_ byte: String) -> String { "8200" + hash28(byte) }

private let anchor = "82 68 68747470733a2f2f" + hash32("ee")  // ["https://", hash]

/// `PoolParams` of the pool `id`.
private func poolParams(_ id: String, relays: String = "80") -> String {
    join(
        "89", hash28(id), hash32("bb"), "01 02 d81e820102 581de0",
        String(repeating: "cc", count: 28), "d9010281", hash28("dd"), relays, "f6")
}

/// The pool state of ledger versions that keep the deposit with the pool.
private func poolState(deposit: String, members: Int = 10) -> String {
    let head = ["89", "8a", "8b"][members - 9]
    return join(
        head, hash32("bb"), members == 11 ? "80" : "", "01 02 d81e820102", credential("cc"),
        "d9010281", hash28("dd"), "80 80", deposit, members > 9 ? "d9010280" : "")
}

/// Joins parts of an answer. A long chain of `+` takes the compiler too long.
private func join(_ parts: String...) -> String { parts.joined() }

private func decode<Model: CBORSerializable>(_: Model.Type, _ hex: String) throws -> Model {
    try Model.fromCBOR(data: Data(hexBytes(hex)))
}

/// Ask a node that answers with `bytes`.
private func ask<Answer: Sendable>(
    _ bytes: [UInt8], version: UInt16 = NodeToClientVersion.v23,
    _ query: @Sendable (NodeToClientConnection) async throws -> Answer
) async throws -> Answer {
    try await ScriptedNode.withClient(
        version: version, script: ScriptedNode.ledgerState(bytes)
    ) { client, _ in try await query(client) }
}

/// `bytes` as a CBOR byte string, the form of a `GetCBOR` answer.
private func byteString(_ bytes: [UInt8]) -> [UInt8] {
    [0x59, UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
}

// MARK: - Epoch state

@Suite("Epoch state in the ledger's order")
struct EpochStateWireTests {

    private static let pool = hash28("99")
    private static let accounts = join(
        "82 a1", credential("11"), "84 81 82 18 7b 1a001e8480 d9010280 81", pool, "81 81 02 a0")

    /// `[[VState, PState, DState], [utxo, deposited, fees, govState, stake, donation]]`
    private static func ledgerState(swapped: Bool = false, fees: String = "1a001426b8") -> String {
        let cert = join("83 83 a0 a0 00 84 a0 a0 a0 a0 84", accounts, "a0 a0 84 a0 a0 00 00")
        let utxo = join("86 a0 1a2292197b", fees, "80 82 a0 a0 19 0309")
        return "82" + (swapped ? utxo + cert : cert + utxo)
    }

    /// `count` entries of the likelihood map in the last part of an epoch state.
    private static func epochState(
        ledgerState: String = ledgerState(), go: String = "83 a0 a0 a0", pools count: Int = 1
    ) -> [UInt8] {
        let entries = (0..<count).map { hash28(String(format: "%02x", $0)) + "81 01" }.joined()
        let map = count > 23 ? "bf" + entries + "ff" : String(format: "%02x", 0xA0 + count) + entries
        return hexBytes(
            join(
                "84 82 18 64 18 c8", ledgerState, "84 83 a0 a0 a0 83 a0 a0 a0", go, "05 82", map,
                "06"))
    }

    private func check(_ state: CurrentEpochState) throws {
        #expect(state.accountState.treasury == 100)
        #expect(state.ledgerState.deposited == 580_000_123)
        #expect(state.ledgerState.fees == 1_320_632)
        #expect(state.ledgerState.donation == 777)
        let account = try #require(state.ledgerState.certState?.dstate.accounts.first)
        #expect(account.reward == 123)
        #expect(account.deposit == 2_000_000)
        #expect(account.poolOperator?.poolKeyHash.payload == Data(repeating: 0x99, count: 28))
        #expect(account.drep != nil)
    }

    @Test("queryCurrentEpochState reads every amount and the certificate state", arguments: [0, 1, 23, 24])
    func epochState(pools: Int) async throws {
        let state = try await ask(byteString(Self.epochState(pools: pools))) {
            try await $0.queryCurrentEpochState()
        }
        try check(state)
        #expect(state.ledgerState.stakeDistr != nil)
        // The placeholder is not a governance state. It is not hidden.
        #expect(state.ledgerState.govState == nil)
        #expect(state.ledgerState.rawGovState == .list([]))
    }

    @Test("queryDebugLedgerState reads the same epoch state")
    func debugState() async throws {
        let bytes = hexBytes("87 0a a0 a0") + Self.epochState() + hexBytes("80 82 a0 01 80")
        let state = try await ask(byteString(bytes)) { try await $0.queryDebugLedgerState() }
        try check(state.epochState)
    }

    @Test("A ledger state with the halves swapped, a wrong amount or one half throws")
    func malformed() throws {
        let hex = { (state: String) in Data(Self.epochState(ledgerState: state)) }
        _ = try CurrentEpochState.fromCBOR(data: hex(Self.ledgerState()))
        for state in [
            Self.ledgerState(swapped: true), Self.ledgerState(fees: "80"),
            Self.ledgerState(fees: "20"), "82 80 80",
        ] {
            #expect(throws: (any Error).self) { try CurrentEpochState.fromCBOR(data: hex(state)) }
        }
    }

    @Test("A third element of the ledger state is accepted")
    func thirdElement() throws {
        let state = "83" + Self.ledgerState().dropFirst(2) + "80"
        try check(CurrentEpochState.fromCBOR(data: Data(Self.epochState(ledgerState: state))))
    }

    @Test("The ledger state is written back in the ledger's order")
    func writesBack() throws {
        let state = try CurrentEpochState.fromCBOR(data: Data(Self.epochState()))
        let written = try CurrentEpochState.fromCBOR(data: state.toCBORData())
        #expect(written == state)
        try check(written)
        guard case .list(let halves) = try state.ledgerState.toPrimitive(),
            case .list(let certState) = halves[0]
        else {
            Issue.record("Not a list")
            return
        }
        #expect(certState.count == 3)
    }

    // MARK: Snapshots

    private static let stake = "a1" + credential("11") + "05"
    private static let delegations = "a1" + credential("11") + pool
    private static let pools = "a1" + pool + poolParams("99")

    // The inputs are in the body: Swift 6.3 finds a circular reference when the arguments of
    // `@Test` use members of the suite this way.
    @Test("A stake snapshot that cannot be read makes the query throw")
    func badSnapshot() async throws {
        let snapshots = [
            // A second pool with a relay of an unknown kind.
            join(
                "83", Self.stake, Self.delegations, "a2", Self.pool, poolParams("99"),
                hash28("98"), poolParams("98", relays: "81 82 03 61 61")),
            // A stake that is a list.
            join(
                "83 a2", credential("11"), "05", credential("12"), "82 05", Self.pool,
                Self.delegations, Self.pools),
            // The pools are missing.
            join("82", Self.stake, Self.delegations),
            "83 01 02 03",
            "80",
        ]
        for go in snapshots {
            await #expect(throws: (any Error).self, "\(go)") {
                try await ask(byteString(Self.epochState(go: go))) {
                    try await $0.queryCurrentEpochState()
                }
            }
        }
    }

    @Test("A well-formed stake snapshot is read")
    func goodSnapshot() async throws {
        let go = "83" + Self.stake + Self.delegations + Self.pools
        let state = try await ask(byteString(Self.epochState(go: go))) {
            try await $0.queryCurrentEpochState()
        }
        #expect(state.snapshots.stakeGo.stake.map(\.lovelace) == [5])
        #expect(state.snapshots.stakeGo.delegations.count == 1)
        #expect(state.snapshots.stakeGo.poolParams.count == 1)
    }

    @Test("The two-element stake snapshot of newer ledgers is read and written back")
    func activeStakeSnapshot() throws {
        let hex = "82 a1" + credential("11") + "82 05" + Self.pool + "a1" + Self.pool + "81 01"
        let snapshot = try decode(StakeSnapshot.self, hex)
        #expect(snapshot.stake.map(\.lovelace) == [5])
        #expect(snapshot.delegations.count == 1)
        #expect(snapshot.poolParams.isEmpty)
        #expect(snapshot.poolSnapshots.count == 1)
        #expect(try Array(snapshot.toCBORData()) == hexBytes(hex))
    }

    // MARK: Newer forms

    /// `[stake, ratio, owners, ownersStake, vrf, (blsKey,) pledge, cost, margin,
    /// numDelegators, account]`, where the pool has 5 of 8 lovelace.
    private static func poolSnapshot(vrf: String, delegators: String, hasBlsKey: Bool) -> String {
        join(
            hasBlsKey ? "8b" : "8a", "05 d81e820508 d9010280 00", hash32(vrf),
            hasBlsKey ? "80" : "", "01 02 d81e820102", delegators, credential("cc"))
    }

    /// Two credentials with 5 and 3 lovelace, and two pools, of which one has no delegator.
    private static func snapshot(hasBlsKey: Bool = true) -> String {
        join(
            "82 a2", credential("11"), "82 05", pool, credential("12"), "82 03", pool, "a2", pool,
            poolSnapshot(vrf: "bb", delegators: "02", hasBlsKey: hasBlsKey), hash28("98"),
            poolSnapshot(vrf: "ba", delegators: "00", hasBlsKey: hasBlsKey))
    }

    private static let empty = "82 a0 a0"

    /// An epoch state with the given mark, set and go.
    private static func epochState(_ mark: String, _ set: String, _ go: String) -> String {
        join("84 82 18 64 18 c8", ledgerState(), "84", mark, set, go, "05 82 a0 06")
    }

    @Test("Snapshots inside a list with Leios values are read", arguments: [
        "83 %@ 00 00",  // cardano-ledger-core 1.22 and 1.23
        "84 %@ 00 00 00",  // 1.25
        "84 %@ 19 0258 19 0190 0a",
    ])
    func wrappedSnapshots(mark: String) async throws {
        let mark = mark.replacingOccurrences(of: "%@", with: Self.snapshot())
        let bytes = hexBytes(
            Self.epochState(mark, "82" + Self.empty + "80", "81" + Self.snapshot()))
        let state = try await ask(byteString(bytes)) { try await $0.queryCurrentEpochState() }
        try check(state)
        let plain = try decode(StakeSnapshot.self, Self.snapshot())
        #expect(plain.stake.map(\.lovelace).sorted() == [3, 5])
        #expect(plain.poolSnapshots.count == 2)
        #expect(state.snapshots.stakeMark == plain)
        #expect(state.snapshots.stakeSet == StakeSnapshot())
        #expect(state.snapshots.stakeGo == plain)
        #expect(state.snapshots.fee == 5)
        // A map has no order, so the entries are compared as sets.
        let written = try CurrentEpochState.fromCBOR(data: state.toCBORData()).snapshots.stakeMark
        #expect(Set(written.stake) == Set(plain.stake))
        #expect(Set(written.delegations) == Set(plain.delegations))
        #expect(written.poolSnapshots == plain.poolSnapshots)
    }

    @Test("A list that does not hold a snapshot throws", arguments: ["81 80", "81 81 82 a0 a0", "81 a0"])
    func wrappedNonsense(hex: String) {
        #expect(throws: (any Error).self) { try decode(StakeSnapshot.self, hex) }
    }

    @Test("The debug ledger state is read with a slot first and without a pool distribution",
          arguments: ["86 0a", "87 1a00989680 0a"], [true, false])
    func newerDebugState(head: String, hasBlsKey: Bool) async throws {
        let snapshot = Self.snapshot(hasBlsKey: hasBlsKey)
        let epochState = Self.epochState(
            "83" + Self.empty + "00 00", "82" + snapshot + "80", "81" + Self.empty)
        let blocks = "a1" + Self.pool
        let hex = join(head, blocks, "07", blocks, "08", epochState, "80 f6")
        let state = try await ask(byteString(hexBytes(hex))) {
            try await $0.queryDebugLedgerState()
        }
        try check(state.epochState)
        #expect(state.epochNo == 10)
        #expect(Array(state.blocksMadePrev.values) == [7])
        #expect(Array(state.blocksMadeCurr.values) == [8])
        #expect(state.pulsingRewUpdate == nil)

        // The set snapshot decides the leaders of this epoch.
        #expect(state.poolDistribution.totalStake == 8)
        #expect(state.poolDistribution.entries.count == 1)
        let entry = try #require(state.poolDistribution.entries.first)
        #expect(entry.poolOperator.poolKeyHash.payload == Data(repeating: 0x99, count: 28))
        #expect(entry.stakeNumerator == 5 && entry.stakeDenominator == 8)
        #expect(entry.absoluteStake == 5)
        #expect(entry.vrfKeyHash.payload == Data(repeating: 0xBB, count: 32))
        let written = try DebugLedgerState.fromCBOR(data: state.toCBORData())
        #expect(written.epochNo == 10)
        #expect(written.poolDistribution == state.poolDistribution)
    }

    @Test("A pool distribution that was sent is not replaced", arguments: ["87 0a", "88 05 0a"])
    func sentDistribution(head: String) throws {
        let hex = join(
            head, "a0 a0", Self.epochState(Self.empty, Self.snapshot(), Self.empty), "80 82 a1",
            hash28("97"), "83 d81e820101 09", hash32("aa"), "09 f6")
        let state = try decode(DebugLedgerState.self, hex)
        #expect(state.epochNo == 10)
        #expect(state.poolDistribution.totalStake == 9)
        #expect(state.poolDistribution.entries.map(\.absoluteStake) == [9])
    }

    @Test("A debug ledger state without any pool distribution throws")
    func noDistribution() {
        // The older snapshot does not have the stake of a pool.
        let older = join("83", Self.stake, Self.delegations, Self.pools)
        let states = [
            join("86 0a a0 a0", Self.epochState(Self.empty, older, Self.empty), "80 f6"),
            // A slot, and then too few elements.
            join("86 05 0a a0 a0", Self.epochState(Self.empty, Self.empty, Self.empty), "80"),
        ]
        for hex in states {
            #expect(throws: LedgerStateDecodingError.self, "\(hex)") {
                try decode(DebugLedgerState.self, hex)
            }
        }
    }
}

// MARK: - Certificate state

@Suite("Certificate state in every form of the ledger")
struct CertStateWireTests {

    private static let tail = "a0 a0 84 a0 a0 00 00"

    @Test("DState reads both account forms", arguments: [
        join(
            "84 82 a1", credential("11"), "84 81 82 18 7b 02 d9010280 81", hash28("99"),
            "81 81 02 a0", tail),
        join("84 a1", credential("11"), "84 18 7b 02", hash28("99"), "81 02", tail),
    ])
    func accounts(hex: String) throws {
        let account = try #require(try decode(DState.self, hex).accounts.first)
        #expect(account.reward == 123)
        #expect(account.deposit == 2)
        #expect(account.poolOperator?.poolKeyHash.payload == Data(repeating: 0x99, count: 28))
        guard case .alwaysAbstain? = account.drep?.credential else {
            Issue.record("Unexpected DRep \(String(describing: account.drep))")
            return
        }
    }

    @Test("DState reads an account without a delegation", arguments: [
        join("84 82 a1", credential("11"), "84 81 82 00 02 d9010280 80 80 a0", tail),
        join("84 a1", credential("11"), "84 00 02 f6 f6", tail),
    ])
    func undelegated(hex: String) throws {
        let state = try decode(DState.self, hex)
        #expect(state.accounts.map(\.deposit) == [2])
        #expect(state.accounts.first?.poolOperator == nil)
        #expect(state.accounts.first?.drep == nil)
        #expect(try DState.fromCBOR(data: state.toCBORData()) == state)
    }

    @Test("DState throws for an account of another form", arguments: [
        "81 01", "84 81 81 01 80 80 80", "84 61 61 02 f6 f6", "84 82 01 02 80 80 80",
        "84 01 02 80 f6",
    ])
    func unknownAccount(account: String) {
        #expect(throws: (any Error).self) {
            try decode(DState.self, "84 82 a1" + credential("11") + account + "a0" + Self.tail)
        }
    }

    @Test("DState writes the form of the released ledgers")
    func writesAccounts() throws {
        let hex = join(
            "84 82 a1", credential("11"), "84 81 82 18 7b 02 d9010280 81", hash28("99"),
            "81 81 02 a0", Self.tail)
        #expect(try Array(decode(DState.self, hex).toCBORData()) == hexBytes(hex))
    }

    @Test("VState reads the anchor of a resignation")
    func resignation() throws {
        let hex = "83 a0 a1" + credential("11") + "82 01 81" + anchor + "00"
        let state = try decode(VState.self, hex)
        guard case .resigned(let read)? = state.committeeAuths.first?.authorization else {
            Issue.record("Not a resignation")
            return
        }
        #expect(read?.url == "https://")
        #expect(try Array(state.toCBORData()) == hexBytes(hex))

        let without = try decode(VState.self, "83 a0 a1" + credential("11") + "82 01 80 00")
        guard case .resigned(nil)? = without.committeeAuths.first?.authorization else {
            Issue.record("Not a resignation without an anchor")
            return
        }
        #expect(throws: (any Error).self) {
            try decode(VState.self, "83 a0 a1" + credential("11") + "82 01 82 01 02 00")
        }
    }

    @Test("PState reads the older layout")
    func olderPools() throws {
        let hex = join(
            "84 a1", hash28("99"), poolParams("99"), "a0 a1", hash28("99"), "05 a1",
            hash28("99"), "07")
        let state = try decode(PState.self, hex)
        #expect(state.stakePools.count == 1)
        #expect(Array(state.retiring.values) == [5])
        #expect(Array(state.deposits.values) == [7])
        #expect(state.poolStates.isEmpty)
    }

    @Test("PState reads the layout with one record per pool", arguments: [9, 10, 11], [true, false])
    func newerPools(members: Int, countsVrfKeys: Bool) throws {
        let hex = join(
            "84", countsVrfKeys ? "a1" + hash32("bb") + "01" : "a0",
            "a1", hash28("99"), poolState(deposit: "07", members: members),
            "a1", hash28("99"), poolParams("99"), "a1", hash28("99"), "05")
        let state = try decode(PState.self, hex)
        let pool = PoolOperator(poolKeyHash: PoolKeyHash(payload: Data(repeating: 0x99, count: 28)))
        #expect(state.stakePools.isEmpty)
        #expect(state.poolStates[pool] != nil)
        #expect(state.futureStakePools[pool] != nil)
        #expect(state.deposits == [pool: 7])
        #expect(state.retiring == [pool: 5])
        #expect(state.vrfKeyHashes[pool]?.payload == Data(repeating: 0xBB, count: 32))
        #expect(try PState.fromCBOR(data: state.toCBORData()) == state)
    }

    @Test("PState reads the set of BLS key hashes after the pools", arguments: [0, 1])
    func blsKeyHashes(pools: Int) throws {
        let states = pools == 0
            ? "a0" : join("a1", hash28("99"), poolState(deposit: "07", members: 11))
        let hex = join("85 a0", states, "a0 a0 d9010281", hash28("77"))
        let state = try decode(PState.self, hex)
        #expect(state.poolStates.count == pools)
        #expect(state.deposits.values.allSatisfy { $0 == 7 })
        #expect(try Array(state.toCBORData()) == hexBytes(hex))
        // The older layout has a map in the same place.
        let older = try decode(PState.self, "85 a0 a0 a0 a0 a1" + hash28("99") + hash32("bb"))
        #expect(older.vrfKeyHashes.count == 1)
    }

    @Test("The error for an era before Conway says so")
    func earlierEra() throws {
        let dstate = "84 82 a0 a0 a0 a0 84 a0 a0 00 00"
        for hex in ["82 84 a0 a0 a0 a0" + dstate, "82 85 a0 a0 a0 a0 80" + dstate] {
            let error = #expect(throws: LedgerStateDecodingError.self) {
                try decode(CertState.self, hex)
            }
            #expect(error.map(String.init(describing:))?.contains("before Conway") == true)
        }
        _ = try decode(CertState.self, "83 83 a0 a0 00 84 a0 a0 a0 a0" + dstate)
    }

    @Test("PState throws for a pool record of another form")
    func unknownPoolRecord() {
        for record in ["81 01", poolState(deposit: "80")] {
            #expect(throws: (any Error).self) {
                try decode(PState.self, "84 a0 a1" + hash28("99") + record + "a0 a0")
            }
        }
    }

    @Test("IncrementalStake reads the credentials map alone")
    func instantStake() throws {
        for hex in ["a1" + credential("11") + "05", "82 a1" + credential("11") + "05 a0"] {
            #expect(try decode(IncrementalStake.self, hex).credentials.map(\.lovelace) == [5])
        }
    }
}

// MARK: - Committee

@Suite("Committee members state")
struct CommitteeMembersWireTests {

    private static func answer(_ members: String...) -> [UInt8] {
        let entries = members.enumerated().map { credential("1\($0.offset)") + $0.element }
        return hexBytes(
            "83 a\(members.count)" + entries.joined() + "81 d81e820203 19 0226")
    }

    private static func member(hot: String = "81 01", change: String = "81 02") -> String {
        "84" + hot + "00 81 190258" + change
    }

    @Test("Every nextEpochChange has the ledger's meaning", arguments: [
        ("81 00", NextEpochChange.toBeEnacted), ("81 01", .toBeRemoved),
        ("81 02", .noChangeExpected), ("81 03", .toBeExpired),
        ("82 04 190258", .termAdjusted(600)),
    ])
    func nextEpochChange(hex: String, expected: NextEpochChange) async throws {
        let state = try await ask(Self.answer(Self.member(change: hex))) {
            try await $0.queryCommitteeMembersState(CommitteeMembersFilter())
        }
        let member = try #require(state.members.first?.state)
        #expect(member.nextEpochChange == expected)
        #expect(member.termExpiry == 600)
        #expect(try Array(expected.toCBORData()) == hexBytes(hex))
    }

    @Test("An unknown nextEpochChange throws", arguments: ["81 04", "81 05", "80", "82 04 20"])
    func unknownChange(hex: String) {
        #expect(throws: (any Error).self) { try decode(NextEpochChange.self, hex) }
    }

    @Test("A resignation has an optional anchor, and does not hide other members")
    func resigned() async throws {
        let bytes = Self.answer(
            Self.member(), Self.member(hot: "82 02 80"), Self.member(hot: "82 02 81" + anchor))
        let state = try await ask(bytes) {
            try await $0.queryCommitteeMembersState(CommitteeMembersFilter())
        }
        #expect(state.members.count == 3)
        let statuses = state.members.map(\.state.hotCredentialStatus)
        #expect(statuses.contains(.notAuthorised))
        #expect(statuses.contains(.resigned(nil)))
        let anchors = statuses.compactMap { status -> LedgerAnchor? in
            guard case .resigned(let anchor) = status else { return nil }
            return anchor
        }
        #expect(anchors.map(\.url) == ["https://"])
    }

    @Test("Every hot credential status is written back", arguments: [
        "82 00" + credential("22"), "81 01", "82 02 80", "82 02 81" + anchor,
    ])
    func statusRoundTrip(hex: String) throws {
        let status = try decode(HotCredentialStatus.self, hex)
        #expect(try Array(status.toCBORData()) == hexBytes(hex))
    }

    @Test("A term expiry of another form throws")
    func termExpiry() throws {
        let hex = { "84 81 01 00" + $0 + "81 02" }
        #expect(try decode(CommitteeMemberState.self, hex("80")).termExpiry == nil)
        #expect(throws: (any Error).self) { try decode(CommitteeMemberState.self, hex("81 20")) }
        #expect(throws: (any Error).self) { try decode(CommitteeMemberState.self, hex("82 01 02")) }
    }
}

// MARK: - Protocol state

@Suite("Protocol state with and without the previous epoch's nonce")
struct ProtocolStateWireTests {

    private static func nonce(_ byte: String) -> String { "82 01" + hash32(byte) }

    /// `[0, [lastSlot, counters, evolving, candidate, epoch, (previousEpoch,) lab, lastBlock]]`
    private static func answer(_ nonces: String...) -> [UInt8] {
        hexBytes(
            "82 00 8\(nonces.count + 2) 82 01 18 2a a1" + hash28("ab") + "03" + nonces.joined())
    }

    private func check(_ state: ChainDepState, previous: UInt8?) {
        let expected = { (byte: UInt8) in Data(repeating: byte, count: 32) }
        #expect(state.lastSlot == 42)
        #expect(state.evolvingNonce == expected(0xB1))
        #expect(state.candidateNonce == expected(0xB2))
        #expect(state.epochNonce == expected(0xB3))
        #expect(state.previousEpochNonce == previous.map(expected))
        #expect(state.labNonce == expected(0xB5))
        #expect(state.lastEpochBlockNonce == expected(0xB6))
        #expect(state.rawExtraFields.isEmpty)
    }

    @Test("A state of seven fields has no previous epoch nonce")
    func sevenFields() async throws {
        let bytes = Self.answer(
            Self.nonce("b1"), Self.nonce("b2"), Self.nonce("b3"), Self.nonce("b5"),
            Self.nonce("b6"))
        let state = try await ask(byteString(bytes), version: NodeToClientVersion.v22) {
            try await $0.queryProtocolState()
        }
        check(state, previous: nil)
        check(try ChainDepState.fromCBOR(data: state.toCBORData()), previous: nil)
    }

    @Test("A state of eight fields has every nonce")
    func eightFields() async throws {
        let bytes = Self.answer(
            Self.nonce("b1"), Self.nonce("b2"), Self.nonce("b3"), Self.nonce("b4"),
            Self.nonce("b5"), Self.nonce("b6"))
        let state = try await ask(byteString(bytes)) { try await $0.queryProtocolState() }
        check(state, previous: 0xB4)
        check(try ChainDepState.fromCBOR(data: state.toCBORData()), previous: 0xB4)
    }

    @Test("A malformed nonce or slot throws")
    func malformed() {
        let good = (1...5).map { _ in Self.nonce("b1") }
        for bad in ["82 01 41 aa", "82 02" + hash32("aa"), "01"] {
            #expect(throws: (any Error).self) {
                try ChainDepState.fromCBOR(
                    data: Data(Self.answer(good[0], bad, good[2], good[3], good[4])))
            }
        }
        #expect(throws: (any Error).self) {
            try decode(ChainDepState.self, "82 00 87 82 02 18 2a a0" + good.joined())
        }
    }
}

// MARK: - Big ledger peers

@Suite("Relays of big ledger peers")
struct BigLedgerPeerRelayWireTests {

    private static let dns = "83 00 1903e9 4b 72656c61792e612e636f6d"
    private static let ipv4 = "83 01 1903e9 9f 01 02 03 04 ff"
    private static let ipv6 =
        "83 02 1903e9 9f 1820 01 0d 18b8 00 00 00 00 00 00 00 00 00 00 00 01 ff"
    private static let srv = "82 03 4b 7372762e6578612e636f6d"
    private static let unknown = "82 04 01"

    /// A snapshot of `version` with one peer for each relay.
    private static func answer(version: Int, _ relays: [String]) -> [UInt8] {
        let peers = relays.map { relay in
            version == 1
                ? "82 82 01 02 82 82 01 02 9f" + relay + "ff"
                : "83 82 01 02 82 01 02 9f" + relay + "ff"
        }.joined()
        let head = version == 1 ? "82 01 82 82 01 18 2a"
            : join("82 02 83 83 01 18 2a", hash32("aa"), String(format: "%02x", relays.count))
        return hexBytes(head + "9f" + peers + "ff")
    }

    @Test("Every kind of relay is read, and no peer hides another", arguments: [1, 2])
    func allKinds(version: Int) async throws {
        let bytes = Self.answer(
            version: version, [Self.dns, Self.ipv4, Self.ipv6, Self.srv, Self.unknown])
        let snapshot = try await ask(
            bytes, version: version == 1 ? NodeToClientVersion.v22 : NodeToClientVersion.v23
        ) { try await $0.queryBigLedgerPeerSnapshot() }

        #expect(snapshot.peers.count == 5)
        #expect(snapshot.peers.flatMap(\.relays) == [
            LedgerPeerRelay(address: "relay.a.com", port: 1001, kind: .dns),
            LedgerPeerRelay(address: "1.2.3.4", port: 1001, kind: .ipv4),
            LedgerPeerRelay(address: "2001:db8:0:0:0:0:0:1", port: 1001, kind: .ipv6),
        ])
        #expect(snapshot.peers.flatMap(\.srvRelays) == ["srv.exa.com"])
        #expect(snapshot.peers.flatMap(\.unknownRelays) == [.list([.uint(4), .uint(1)])]
            || snapshot.peers.flatMap(\.unknownRelays) == [.list([.int(4), .int(1)])])

        let written = try BigLedgerPeerSnapshot.fromCBOR(data: snapshot.toCBORData())
        #expect(written.peers == snapshot.peers)
    }

    @Test("The host text has the form that peer sharing gives")
    func hostText() throws {
        let address = PeerAddress.ipv6(addr: (0x2001_0DB8, 0, 0, 1), port: 1001)
        let snapshot = try BigLedgerPeerSnapshot.fromCBOR(
            data: Data(Self.answer(version: 2, [Self.ipv6])))
        #expect(snapshot.peers.first?.relays.first?.address == address.host)
    }

    @Test("The kind follows from the form of the address")
    func inferredKind() {
        #expect(LedgerPeerRelay(address: "1.2.3.4", port: 1).kind == .ipv4)
        #expect(LedgerPeerRelay(address: "2001:db8::1", port: 1).kind == .ipv6)
        #expect(LedgerPeerRelay(address: "relay.a.com", port: 1).kind == .dns)
    }

    @Test("Addresses in lists of definite length are read")
    func definite() throws {
        let snapshot = try BigLedgerPeerSnapshot.fromCBOR(
            data: Data(Self.answer(version: 2, ["83 01 01 84 01 02 03 04"])))
        #expect(snapshot.peers.first?.relays.map(\.address) == ["1.2.3.4"])
    }

    @Test("A malformed relay throws", arguments: [
        "80", "82 00 01", "83 01 01 83 01 02 03", "83 01 01 84 01 02 03 190100",
        "83 02 01 84 01 02 03 04", "83 00 1a00010000 41 61", "83 00 01 41 ff", "82 03 01",
    ])
    func malformed(relay: String) {
        #expect(throws: (any Error).self) {
            try BigLedgerPeerSnapshot.fromCBOR(data: Data(Self.answer(version: 2, [relay])))
        }
    }
}

// MARK: - Values that a conversion or a fraction cannot take

@Suite("Ledger answers with numbers out of range throw")
struct LedgerNumberTests {

    private static let vrf = hash32("bb")
    private static let maxFraction = "d81e 82 01 1bffffffffffffffff"
    private static let half = "82 01 02"

    @Test("A negative reward throws")
    func negativeReward() async throws {
        let answer = { (reward: String) in hexBytes("82 a0 a1" + credential("11") + reward) }
        let query = { @Sendable (client: NodeToClientConnection) in
            try await client.queryFilteredDelegationsAndRewardAccounts([])
        }
        #expect(try await ask(answer("05"), query).rewardAccounts.map(\.lovelace) == [5])
        await #expect(throws: (any Error).self) { try await ask(answer("20"), query) }
    }

    /// Each reader with the fraction in its place, as a bare list or in tag 30.
    private static func readers(_ fraction: String) -> [@Sendable () throws -> Void] {
        [
            { _ = try decode(CommitteeMembersState.self, "83 a0 81" + fraction + "05") },
            {
                _ = try decode(
                    BigLedgerPeerSnapshot.self,
                    join("82 01 82 82 01 05 81 82", fraction, "82", half, "80"))
            },
            {
                _ = try decode(
                    RewardInfoPools.self,
                    join(
                        "82 84 01", half, "01 01 a1", hash28("99"), "86 01 01 01 01", fraction,
                        "fb3ff0000000000000"))
            },
            {
                _ = try decode(
                    RewardProvenance.self,
                    join("90 01 a0 01 01 01 01 01 01", half, "01", fraction, "01 01 01 a0 a0"))
            },
            { _ = try decode(PoolDistr.self, join("a1", hash28("99"), "82", fraction, vrf)) },
        ]
    }

    @Test("A fraction with a denominator of zero throws", arguments: ["82 01 00", "d81e 82 01 00"])
    func zeroDenominator(fraction: String) {
        for reader in Self.readers(fraction) { #expect(throws: (any Error).self) { try reader() } }
    }

    @Test("A fraction in range is read", arguments: ["82 01 02", "d81e 82 01 02"])
    func validFraction(fraction: String) throws {
        for reader in Self.readers(fraction) { try reader() }
    }

    @Test("A denominator of 2^64-1 never traps")
    func largeDenominator() {
        // The models that hold signed parts refuse it; the others may keep it.
        for reader in Self.readers(Self.maxFraction) { _ = try? reader() }
        #expect(throws: (any Error).self) {
            try decode(PoolDistr.self, join("a1", hash28("99"), "82", Self.maxFraction, Self.vrf))
        }
    }

    @Test("A vote of 2^64-1 throws")
    func vote() throws {
        #expect(throws: (any Error).self) { try VoteHelpers.readVote(.uint(.max)) }
        #expect(throws: (any Error).self) { try VoteHelpers.readVote(.int(-1)) }
        #expect(try VoteHelpers.readVote(.uint(1)) == .yes)
    }

    @Test("A pool under two forms of its key throws when it is written")
    func repeatedKey() throws {
        let pool = PoolOperator(poolKeyHash: PoolKeyHash(payload: Data(repeating: 0x99, count: 28)))
        let entry = PoolDistrEntry(
            poolOperator: pool, stakeNumerator: 1, stakeDenominator: 2,
            vrfKeyHash: VrfKeyHash(payload: Data(repeating: 0xBB, count: 32)))
        _ = try PoolDistr(entries: [entry]).toPrimitive()
        #expect(throws: (any Error).self) { try PoolDistr(entries: [entry, entry]).toPrimitive() }
    }

    @Test("PoolDistr throws for a malformed amount of stake")
    func poolStake() throws {
        let hex = { (absolute: String, total: String) in
            join("82 a1", hash28("99"), "83", Self.half, absolute, Self.vrf, total)
        }
        let distribution = try decode(PoolDistr.self, hex("05", "06"))
        #expect(distribution.entries.map(\.absoluteStake) == [5])
        #expect(distribution.totalStake == 6)
        #expect(throws: (any Error).self) { try decode(PoolDistr.self, hex("6161", "06")) }
        #expect(throws: (any Error).self) { try decode(PoolDistr.self, hex("05", "6161")) }
    }

    @Test("PoolState throws for a registered pool without a deposit")
    func missingDeposit() throws {
        let hex = { "84 a1" + hash28("99") + poolParams("99") + "a0 a0" + $0 }
        #expect(try decode(PoolState.self, hex("a1" + hash28("99") + "07")).entries.map(\.deposit) == [7])
        #expect(throws: (any Error).self) { try decode(PoolState.self, hex("a0")) }
    }
}

// MARK: - Ratification

@Suite("Ratification state in every form of a set")
struct RatifyStateWireTests {

    private static func enactState() -> [UInt8] {
        hexBytes("87 80 82" + anchor + "f6") + ProtocolParametersFixture.bytes
            + ProtocolParametersFixture.bytes + hexBytes("01 a0 84 80 80 80 80")
    }

    private static func ids(_ count: Int, indefinite: Bool) -> String {
        let ids = (0..<count).map { "82" + hash32(String(format: "%02x", $0)) + "00" }.joined()
        if indefinite { return "9f" + ids + "ff" }
        return (count > 23 ? "98" : "") + String(format: "%02x", count > 23 ? count : 0x80 + count) + ids
    }

    private static let proposal = join(
        "87 82", hash32("aa"), "00 a0 a0 a0 84 01 581de0", String(repeating: "cc", count: 28),
        "81 06", anchor, "01 02")

    private static func answer(enacted: String = "80", expired: String) -> [UInt8] {
        [0x84] + enactState() + hexBytes(enacted + expired + "f4")
    }

    private static let expiredSets: [(String, Int)] = [
        ("d90102" + ids(23, indefinite: false), 23), ("d90102" + ids(24, indefinite: false), 24),
        ("d90102" + ids(24, indefinite: true), 24), ("d90102" + ids(1, indefinite: true), 1),
        (ids(24, indefinite: true), 24), ("d9010280", 0),
    ]

    @Test("queryRatifyState reads every expired proposal", arguments: expiredSets)
    func expired(set: String, count: Int) async throws {
        let state = try await ask(Self.answer(expired: set)) { try await $0.queryRatifyState() }
        #expect(state.expired.count == count)
    }

    @Test("queryRatifyState throws for expired proposals of another form", arguments: [
        "d90102 a0", "a0", "01",
    ])
    func malformedExpired(set: String) async throws {
        await #expect(throws: (any Error).self) {
            try await ask(Self.answer(expired: set)) { try await $0.queryRatifyState() }
        }
    }

    @Test("Enacted proposals are read from lists of both forms, and a map throws")
    func enacted() throws {
        for list in ["81" + Self.proposal, "9f" + Self.proposal + "ff"] {
            let bytes = Self.answer(enacted: list, expired: "d9010280")
            #expect(try RatifyState.fromCBOR(data: Data(bytes)).enacted.count == 1)
        }
        #expect(throws: (any Error).self) {
            try RatifyState.fromCBOR(data: Data(Self.answer(enacted: "a0", expired: "d9010280")))
        }
    }

    @Test("Proposals and stake pools are read from lists of both forms, and a map throws")
    func otherSets() throws {
        for hex in ["81" + Self.proposal, "9f" + Self.proposal + "ff"] {
            #expect(try decode(ActiveProposals.self, hex).proposals.count == 1)
        }
        #expect(throws: (any Error).self) { try decode(ActiveProposals.self, "a0") }
        for hex in ["d9010281" + hash28("99"), "d90102 9f" + hash28("99") + "ff"] {
            #expect(try decode(StakePools.self, hex).poolOperators.count == 1)
        }
        #expect(throws: (any Error).self) { try decode(StakePools.self, "d90102 a0") }
    }
}

// MARK: - Protocol parameters

@Suite("Protocol parameters with a later Plutus language")
struct LaterPlutusLanguageTests {

    @Test("Both parameter queries keep the cost model of language 3")
    func language3() async throws {
        let bytes = ProtocolParametersFixture.bytesWithLanguage3
        let current = try await ask(bytes) { try await $0.queryProtocolParameters() }
        let future = try await ask([0x81] + bytes) { try await $0.queryFuturePParams() }
        for parameters in [current, future] {
            let parameters = try #require(parameters)
            #expect(parameters.costModels.otherLanguages == [3: (7000..<7030).map { Int64($0) }])
            #expect(parameters.costModels.PlutusV1.count == 166)
            #expect(try Array(parameters.toCBORData()) == bytes)
        }
        let control = try ProtocolParameters.fromCBOR(data: Data(ProtocolParametersFixture.bytes))
        #expect(current != control)
    }

    @Test("Language 3 alone does not give empty cost models")
    func onlyLanguage3() async throws {
        let parameters = try await ask(ProtocolParametersFixture.bytesWithOnlyLanguage3) {
            try await $0.queryProtocolParameters()
        }
        #expect(parameters.costModels.otherLanguages == [3: [7000, 7001]])
    }

    @Test("Without another language the parameters are written back unchanged")
    func control() async throws {
        let bytes = ProtocolParametersFixture.bytes
        let parameters = try await ask(bytes) { try await $0.queryProtocolParameters() }
        #expect(parameters.costModels.otherLanguages.isEmpty)
        #expect(try Array(parameters.toCBORData()) == bytes)
    }
}
