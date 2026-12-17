import Foundation

/// Errors thrown by `PTPBinaryReader` when reading malformed or truncated PTP binary buffers.
public enum PTPBinaryCodecError: Error, Sendable, Equatable {
    case unexpectedEndOfData(needed: Int, remaining: Int)
    case outOfBounds(offset: Int, needed: Int, totalLength: Int)
    case missingNullTerminator
    case invalidUTF8String
}

/// Bounds-checked Little-Endian binary reader for PTP payloads.
///
/// Handles `Data` slices with arbitrary `startIndex` safely without unaligned pointer casts.
public struct PTPBinaryReader: Sendable {
    public let data: Data
    public private(set) var offset: Int

    public init(data: Data, offset: Int = 0) {
        self.data = data
        self.offset = max(0, min(offset, data.count))
    }

    /// Number of unread bytes remaining from `offset` to the end of `data`.
    public var remainingCount: Int {
        max(0, data.count - offset)
    }

    public var isAtEnd: Bool {
        offset >= data.count
    }

    // MARK: - Cursor-based Reads

    public mutating func readUInt16() throws -> UInt16 {
        let value = try readUInt16(at: offset)
        offset += 2
        return value
    }

    public mutating func readUInt32() throws -> UInt32 {
        let value = try readUInt32(at: offset)
        offset += 4
        return value
    }

    public mutating func readUInt64() throws -> UInt64 {
        let value = try readUInt64(at: offset)
        offset += 8
        return value
    }

    public mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remainingCount else {
            throw PTPBinaryCodecError.unexpectedEndOfData(needed: max(0, count), remaining: remainingCount)
        }
        let start = data.startIndex + offset
        let end = start + count
        offset += count
        return data[start..<end]
    }

    public mutating func skip(_ count: Int) throws {
        guard count >= 0, count <= remainingCount else {
            throw PTPBinaryCodecError.unexpectedEndOfData(needed: max(0, count), remaining: remainingCount)
        }
        offset += count
    }

    /// Reads a null-terminated UTF-8/ASCII string starting at the current cursor.
    ///
    /// - Parameter allowEOF: When `false` (default), throws `missingNullTerminator` if no `0x00` byte is found.
    ///   When `true`, decodes bytes up to the first `0x00` or the end of the buffer (matching bounded C-string parsing).
    public mutating func readNullTerminatedString(allowEOF: Bool = false) throws -> String {
        let (string, bytesConsumed) = try readNullTerminatedStringWithLength(at: offset, allowEOF: allowEOF)
        offset += bytesConsumed
        return string
    }

    // MARK: - Offset-based Random-Access Reads

    public func readUInt16(at byteOffset: Int) throws -> UInt16 {
        try requireRange(at: byteOffset, length: 2)
        let base = data.startIndex + byteOffset
        let b0 = UInt16(data[base])
        let b1 = UInt16(data[base + 1]) << 8
        return b0 | b1
    }

    public func readUInt32(at byteOffset: Int) throws -> UInt32 {
        try requireRange(at: byteOffset, length: 4)
        let base = data.startIndex + byteOffset
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1]) << 8
        let b2 = UInt32(data[base + 2]) << 16
        let b3 = UInt32(data[base + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    public func readUInt64(at byteOffset: Int) throws -> UInt64 {
        try requireRange(at: byteOffset, length: 8)
        let low = UInt64(try readUInt32(at: byteOffset))
        let high = UInt64(try readUInt32(at: byteOffset + 4))
        return low | (high << 32)
    }

    /// Reads a null-terminated UTF-8/ASCII string starting at `byteOffset`.
    public func readNullTerminatedString(at byteOffset: Int, allowEOF: Bool = false) throws -> String {
        try readNullTerminatedStringWithLength(at: byteOffset, allowEOF: allowEOF).string
    }

    // MARK: - Private Helpers

    private func requireRange(at byteOffset: Int, length: Int) throws {
        guard byteOffset >= 0, length >= 0, byteOffset <= data.count, length <= data.count - byteOffset else {
            throw PTPBinaryCodecError.outOfBounds(offset: byteOffset, needed: length, totalLength: data.count)
        }
    }

    private func readNullTerminatedStringWithLength(
        at byteOffset: Int,
        allowEOF: Bool
    ) throws -> (string: String, bytesConsumed: Int) {
        guard byteOffset >= 0, byteOffset <= data.count else {
            throw PTPBinaryCodecError.outOfBounds(offset: byteOffset, needed: 1, totalLength: data.count)
        }

        if byteOffset == data.count {
            if allowEOF {
                return ("", 0)
            }
            throw PTPBinaryCodecError.unexpectedEndOfData(needed: 1, remaining: 0)
        }

        let start = data.startIndex + byteOffset
        let slice = data[start..<data.endIndex]

        if let nullIndex = slice.firstIndex(of: 0) {
            let stringSlice = data[start..<nullIndex]
            guard let string = String(data: stringSlice, encoding: .utf8) else {
                throw PTPBinaryCodecError.invalidUTF8String
            }
            let consumed = (nullIndex - start) + 1
            return (string, consumed)
        }

        guard allowEOF else {
            throw PTPBinaryCodecError.missingNullTerminator
        }

        guard let string = String(data: slice, encoding: .utf8) else {
            throw PTPBinaryCodecError.invalidUTF8String
        }
        return (string, slice.count)
    }
}

/// Little-Endian binary writer for PTP command blocks and payloads.
public struct PTPBinaryWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 0) {
        self.data = Data(capacity: capacity)
    }

    public mutating func write(_ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public mutating func write(_ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public mutating func write(_ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public mutating func write(_ bytes: Data) {
        data.append(bytes)
    }

    public mutating func writeNullTerminatedString(_ string: String) {
        data.append(contentsOf: string.utf8)
        data.append(0x00)
    }
}

/// Namespace exposing PTP binary packet builders.
public enum PTPBinaryCodec: Sendable {
    /// PTP Command Block container type (`0x0001`).
    public static let commandBlockContainerType: UInt16 = 1

    public static func buildPTPCommandPacket(
        opcode: UInt16,
        params: [UInt32],
        transactionID: UInt32 = 0
    ) -> Data {
        PTPCore.buildPTPCommandPacket(opcode: opcode, params: params, transactionID: transactionID)
    }

    public static func buildSetPropExPayload(propCode: UInt32, value: UInt32) -> Data {
        PTPCore.buildSetPropExPayload(propCode: propCode, value: value)
    }
}

/// Builds a standard PTP Command Block packet for `ImageCaptureCore`:
/// `[length: UInt32][type=1: UInt16][opcode: UInt16][transactionID: UInt32][params...]`
/// all encoded in Little-Endian byte order.
public func buildPTPCommandPacket(
    opcode: UInt16,
    params: [UInt32],
    transactionID: UInt32 = 0
) -> Data {
    let headerLength = 12
    let totalLength = headerLength + (params.count * 4)
    var writer = PTPBinaryWriter(capacity: totalLength)
    writer.write(UInt32(totalLength))
    writer.write(PTPBinaryCodec.commandBlockContainerType)
    writer.write(opcode)
    writer.write(transactionID)
    for param in params {
        writer.write(param)
    }
    return writer.data
}

/// Builds the 12-byte Little-Endian payload for Canon `SetDevicePropValueEx (0x9110)`:
/// `[12: UInt32, propCode: UInt32, value: UInt32]`.
public func buildSetPropExPayload(propCode: UInt32, value: UInt32) -> Data {
    var writer = PTPBinaryWriter(capacity: 12)
    writer.write(UInt32(12))
    writer.write(propCode)
    writer.write(value)
    return writer.data
}
