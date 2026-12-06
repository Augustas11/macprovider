import Foundation
import NIOCore

/// Binary wire framing for `engine.sock` between `macprovider-cli` and `malibu-engine`.
///
/// Header layout (14 bytes, big-endian):
///   - [0..<4]  `UInt32` payloadLength (max 32 MiB)
///   - [4..<12] `UInt64` streamID (`0` = control / lifecycle / events, `>0` = inference stream)
///   - [12]     `UInt8`  opcode (`EngineFrameOpcode`)
///   - [13]     `UInt8`  flags (`EngineFrameFlags`)
///   - [14...]  payload bytes (`JSON` or raw UTF-8)
public enum EngineFrameOpcode: UInt8, Sendable, Equatable, CaseIterable {
    case hello = 0x01
    case helloAck = 0x02
    case detach = 0x03
    case detachAck = 0x04
    case helloChallenge = 0x05
    case helloResponse = 0x06

    case controlRequest = 0x10
    case controlResponse = 0x11
    case eventPush = 0x12
    case controlCancel = 0x13

    case inferStart = 0x20
    case inferAdmitted = 0x21
    case inferChunk = 0x22
    case inferComplete = 0x23
    case inferError = 0x24
    case inferCredit = 0x25
    case inferCancel = 0x26

    case ping = 0x30
    case pong = 0x31
}

public struct EngineFrameFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let endOfStream = EngineFrameFlags(rawValue: 1 << 0)
    public static let known: EngineFrameFlags = [.endOfStream]
}

public enum EngineFramingError: Error, Equatable, Sendable {
    case payloadTooLarge(UInt32)
    case unknownOpcode(UInt8)
    case unknownFlags(UInt8)
}

public struct EngineWireFrame: Sendable, Equatable {
    public static let headerBytes = 14
    public static let maxPayloadBytes = 32 * 1024 * 1024

    public let streamID: UInt64
    public let opcode: EngineFrameOpcode
    public let flags: EngineFrameFlags
    public let payload: Data

    public init(
        streamID: UInt64,
        opcode: EngineFrameOpcode,
        flags: EngineFrameFlags = [],
        payload: Data = Data()
    ) {
        self.streamID = streamID
        self.opcode = opcode
        self.flags = flags
        self.payload = payload
    }
}

public final class EngineFrameDecoder: ByteToMessageDecoder, @unchecked Sendable {
    public typealias InboundOut = EngineWireFrame

    // Mutated strictly on the channel's EventLoop.
    private var maxPayloadLimit: UInt32

    public init(initialMaxPayloadBytes: Int = EngineWireFrame.maxPayloadBytes) {
        self.maxPayloadLimit = UInt32(max(1024, min(initialMaxPayloadBytes, EngineWireFrame.maxPayloadBytes)))
    }

    public func raiseMaxPayloadBytes(_ limit: Int) {
        let clamped = UInt32(max(1024, min(limit, EngineWireFrame.maxPayloadBytes)))
        if clamped > maxPayloadLimit {
            maxPayloadLimit = clamped
        }
    }

    public func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard buffer.readableBytes >= EngineWireFrame.headerBytes else {
            return .needMoreData
        }
        let readerIndex = buffer.readerIndex
        guard let payloadLength = buffer.getInteger(at: readerIndex, as: UInt32.self),
              let streamID = buffer.getInteger(at: readerIndex + 4, as: UInt64.self),
              let rawOpcode = buffer.getInteger(at: readerIndex + 12, as: UInt8.self),
              let rawFlags = buffer.getInteger(at: readerIndex + 13, as: UInt8.self) else {
            return .needMoreData
        }
        guard payloadLength <= maxPayloadLimit else {
            throw EngineFramingError.payloadTooLarge(payloadLength)
        }
        guard let opcode = EngineFrameOpcode(rawValue: rawOpcode) else {
            throw EngineFramingError.unknownOpcode(rawOpcode)
        }
        let unknownBits = rawFlags & ~EngineFrameFlags.known.rawValue
        guard unknownBits == 0 else {
            throw EngineFramingError.unknownFlags(rawFlags)
        }
        let totalLength = EngineWireFrame.headerBytes + Int(payloadLength)
        guard buffer.readableBytes >= totalLength else {
            return .needMoreData
        }

        buffer.moveReaderIndex(forwardBy: EngineWireFrame.headerBytes)
        let bytes = buffer.readBytes(length: Int(payloadLength)) ?? []
        context.fireChannelRead(wrapInboundOut(EngineWireFrame(
            streamID: streamID,
            opcode: opcode,
            flags: EngineFrameFlags(rawValue: rawFlags),
            payload: Data(bytes)
        )))
        return .continue
    }
}

public final class EngineFrameEncoder: MessageToByteEncoder, @unchecked Sendable {
    public typealias OutboundIn = EngineWireFrame

    public init() {}

    public func encode(data: EngineWireFrame, out: inout ByteBuffer) throws {
        guard data.payload.count <= EngineWireFrame.maxPayloadBytes else {
            throw EngineFramingError.payloadTooLarge(UInt32(clamping: data.payload.count))
        }
        out.reserveCapacity(EngineWireFrame.headerBytes + data.payload.count)
        out.writeInteger(UInt32(data.payload.count))
        out.writeInteger(data.streamID)
        out.writeInteger(data.opcode.rawValue)
        out.writeInteger(data.flags.rawValue)
        out.writeBytes(data.payload)
    }
}
