import NIOCore
import NIOExtras
import Metrics

/// Encodes `MuxSDU` values into the 8-byte-header wire format.
public struct MuxFrameEncoder: MessageToByteEncoder, Sendable {
    public typealias OutboundIn = MuxSDU

    public init() {}

    public func encode(data sdu: MuxSDU, out: inout ByteBuffer) throws {
        let length = sdu.payload.readableBytes
        // The length field must describe the payload that follows it.
        guard length == Int(sdu.payloadLength) else {
            throw MuxError.payloadTooLarge(
                protocolID: sdu.miniProtocolID, length: length, max: Int(sdu.payloadLength))
        }
        out.writeInteger(sdu.timestamp,     endianness: .big)
        out.writeInteger(sdu.protocolID,    endianness: .big)
        out.writeInteger(sdu.payloadLength, endianness: .big)
        out.writeImmutableBuffer(sdu.payload)

        CardanoMetrics
            .counter(CardanoMetrics.bytesSentTotal)
            .increment(by: 8 + length)
    }
}
