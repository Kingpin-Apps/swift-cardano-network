import Foundation
import NIOCore
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoNetwork

/// Full blocks carry a tag that is not the era index of headers: 0 and 1 are Byron, and
/// 2 to 7 are Shelley to Conway.
@Suite("Full blocks are read as the era they were written in")
struct FullBlockEraTests {

    /// `bytes` in tag 24.
    private static func embedded(_ bytes: [UInt8]) -> [UInt8] {
        var buffer = ByteBuffer(hex: "d818")
        CBORLite.writeByteString(bytes, into: &buffer)
        return Array(buffer.readableBytesView)
    }

    /// A node-to-client RollForward with the block.
    private static func rollForward(_ block: [UInt8]) -> [UInt8] {
        hexBytes("83 02") + embedded(block) + hexBytes("82 80 00")
    }

    private static func eraIndex(_ block: EraBlock) -> UInt64 {
        switch block {
        case .byron: return 0
        case .shelley: return 1
        case .allegra: return 2
        case .mary: return 3
        case .alonzo: return 4
        case .babbage: return 5
        case .conway: return 6
        }
    }

    private static func fetch(_ blocks: [[UInt8]]) async throws -> [EraBlock] {
        var answers = [hexBytes("81 02")]
        answers += blocks.map { hexBytes("82 04") + embedded($0) }
        answers.append(hexBytes("81 05"))
        return try await ScriptedNode.withPeer(script: { [answers] _, _ in answers }) { peer, _ in
            try await peer.blockFetch.fetch(from: .origin, to: .origin)
        }
    }

    @Test("Typed BlockFetch", arguments: RecordedBlock.allCases)
    func blockFetch(recorded: RecordedBlock) async throws {
        let blocks = try await Self.fetch([recorded.bytes])
        #expect(blocks.map(Self.eraIndex) == [recorded.eraIndex])
    }

    @Test("Raw node-to-client ChainSync", arguments: RecordedBlock.allCases)
    func rawChainSync(recorded: RecordedBlock) async throws {
        let message = Self.rollForward(recorded.bytes)
        let event = try await ScriptedNode.withClient(script: { _, _ in [message] }) { client, _ in
            let events: AsyncThrowingStream<ChainEvent, Error> = client.chainSync.follow()
            return try await events.first { _ in true }
        }
        guard case .rollForward(let raw, _) = event else {
            Issue.record("Unexpected event \(String(describing: event))")
            return
        }
        #expect(raw.era == recorded.eraIndex)
        // Byron keeps the tag, which tells its two kinds of block apart.
        let expected = recorded.eraIndex == 0 ? recorded.bytes : Array(recorded.bytes.dropFirst(2))
        #expect(Array(raw.rawCBOR.readableBytesView) == expected)
        #expect(Self.eraIndex(try raw.decodeEra()) == recorded.eraIndex)
    }

    @Test("Typed node-to-client ChainSync", arguments: RecordedBlock.allCases)
    func typedChainSync(recorded: RecordedBlock) async throws {
        let message = Self.rollForward(recorded.bytes)
        let event = try await ScriptedNode.withClient(script: { _, _ in [message] }) { client, _ in
            let events: AsyncThrowingStream<EraBlockEvent, Error> = client.chainSync.follow()
            return try await events.first { _ in true }
        }
        guard case .rollForward(let block, _) = event else {
            Issue.record("Unexpected event \(String(describing: event))")
            return
        }
        #expect(Self.eraIndex(block) == recorded.eraIndex)
    }

    @Test("The two kinds of Byron block are told apart")
    func byronKinds() async throws {
        let blocks = try await [RecordedBlock.byronBoundary, .byronMain].asyncMap {
            try await Self.fetch([$0.bytes])
        }
        let kinds = blocks.joined().map { block -> String in
            guard case .byron(let byron) = block else { return "none" }
            switch byron.header {
            case .ebb: return "boundary"
            case .bft: return "main"
            }
        }
        #expect(kinds == ["boundary", "main"])
    }

    @Test("A block of a later era is passed on raw, and only decoding it throws", arguments: [
        ("08", 7), ("17", 22), ("1b ffffffffffffffff", UInt64.max - 1),
    ])
    func laterEra(tag: String, era: UInt64) async throws {
        let body = Array(RecordedBlock.conway.bytes.dropFirst(2))
        let later = hexBytes("82" + tag) + body
        let messages = [Self.rollForward(later), Self.rollForward(RecordedBlock.conway.bytes)]
        let next = Counter()
        let blocks = try await ScriptedNode.withClient(
            script: { _, _ in
                let index = next.increment()
                return index < messages.count ? [messages[index]] : []
            }
        ) { client, _ in
            let events: AsyncThrowingStream<ChainEvent, Error> = client.chainSync.follow()
            var blocks: [RawBlock] = []
            for try await event in events {
                if case .rollForward(let block, _) = event { blocks.append(block) }
                if blocks.count == 2 { break }
            }
            return blocks
        }
        #expect(blocks.map(\.era) == [era, CardanoEraIndex.conway])
        #expect(blocks.first.map { Array($0.rawCBOR.readableBytesView) } == body)
        #expect(throws: RawBlockError.unsupportedEra(era)) { try blocks.first?.decodeEra() }
        #expect(throws: Never.self) { try blocks.last?.decodeEra() }

        await #expect(throws: RawBlockError.unsupportedEra(era)) { try await Self.fetch([later]) }
    }

    @Test("The era index of a node-to-node header is not changed", arguments: 0...6)
    func headers(era: Int) throws {
        var message = ByteBuffer(
            bytes: hexBytes("83 02 82") + [UInt8(era)] + hexBytes("d818 42 0102 82 80 00"))
        guard case .rollForward(let header, _) = try ChainSyncCodec().decode(&message) else {
            Issue.record("Not a RollForward")
            return
        }
        #expect(header.era == UInt64(era))
        #expect(Array(header.rawCBOR.readableBytesView) == [1, 2])
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    /// The value before it is raised.
    func increment() -> Int { lock.withLock { defer { value += 1 }; return value } }
}

extension Array {
    fileprivate func asyncMap<Result>(
        _ transform: (Element) async throws -> Result
    ) async rethrows -> [Result] {
        var results: [Result] = []
        for element in self { results.append(try await transform(element)) }
        return results
    }
}
