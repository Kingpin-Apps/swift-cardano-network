import Logging
import NIOCore
import NIOEmbedded

@testable import SwiftCardanoNetwork

/// An active in-memory channel with a demultiplexer.
func makeChannel(_ logger: Logger) async throws -> (NIOAsyncTestingChannel, DemuxHandler) {
    let channel = NIOAsyncTestingChannel()
    let demux = DemuxHandler(logger: logger)
    try await channel.pipeline.addHandler(demux)
    try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
    return (channel, demux)
}
