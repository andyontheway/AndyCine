import Foundation

/// Parsed events emitted by Canon EOS `GetEvent (0x9116)`.
public enum CanonPTPEvent: Sendable, Equatable, Hashable {
    case requestObjectTransfer(objectID: UInt32, formatCode: UInt32, size: UInt32, filename: String)
    case objectAdded(objectID: UInt32, formatCode: UInt32, size: UInt64, filename: String)
    case propValueChanged(propCode: UInt32, value: UInt32)
    case availListChanged(propCode: UInt32, values: [UInt32])
    case unknown(code: UInt32, rawLength: Int)
}

/// Parses the concatenated Little-Endian event blocks returned by Canon EOS `GetEvent (0x9116)`.
///
/// Field offsets follow the Canon EOS PTP binary layout documented in `libgphoto2` (`ptp-pack.c`):
/// - Block header: `[size: UInt32 @ 0x00][eventCode: UInt32 @ 0x04][payload...]`
/// - Terminates when `size == 0`, `(size == 8 && eventCode == 0)`, or the buffer ends/truncates.
public struct CanonEventParser: Sendable {
    // Common header offsets (`ptp-pack.c`: PTP_cee_*)
    private enum Offset {
        static let headerSize = 0x08

        // PropValueChanged (0xC189) & AvailListChanged (0xC18A)
        static let dpc = 0x08
        static let propValData = 0x0C
        static let propValMinBlockSize = 0x10

        static let dpdType = 0x0C
        static let dpdCount = 0x10
        static let dpdData = 0x14

        // RequestObjectTransfer (0xC186) (`PTP_cee_OI_*`)
        static let oiHandle = 0x08
        static let oiOFC = 0x0C
        static let oiSize = 0x14
        static let oiName = 0x1C

        // ObjectAddedEx (0xC181) (`PTP_cee_OA_*`)
        static let oaHandle = 0x08
        static let oaOFC = 0x10
        static let oaSize = 0x1C
        static let oaName = 0x28

        // ObjectAddedEx64 (0xC1A7) (`PTP_cee_OA64_*`)
        static let oa64Handle = 0x08
        static let oa64OFC = 0x10
        static let oa64Size = 0x1C
        static let oa64Name = 0x2C
    }

    public init() {}

    /// Parses all complete Canon EOS event blocks from a `GetEvent (0x9116)` data buffer.
    /// Truncated trailing blocks or malformed lengths terminate parsing safely without crashing.
    public func parse(_ data: Data) -> [CanonPTPEvent] {
        var events: [CanonPTPEvent] = []
        let reader = PTPBinaryReader(data: data)
        var offset = 0

        while offset < data.count {
            let remaining = data.count - offset
            guard remaining >= 4 else {
                break
            }

            guard let blockSizeU32 = try? reader.readUInt32(at: offset) else {
                break
            }

            // End of event stream marker: size == 0.
            if blockSizeU32 == 0 {
                break
            }

            // A valid event block must include at least the 8-byte [size][eventCode] header.
            guard blockSizeU32 >= UInt32(Offset.headerSize), remaining >= Offset.headerSize else {
                break
            }

            guard let eventCode = try? reader.readUInt32(at: offset + 4) else {
                break
            }

            // Canon EOS end-of-event-list marker: size == 8, eventCode == 0.
            if blockSizeU32 == UInt32(Offset.headerSize) && eventCode == 0 {
                break
            }

            // Guard against truncated trailing blocks and integer overflow.
            guard UInt64(blockSizeU32) <= UInt64(remaining) else {
                break
            }

            let blockSize = Int(blockSizeU32)
            let blockStart = data.startIndex + offset
            let blockEnd = blockStart + blockSize
            let blockData = data[blockStart..<blockEnd]

            let event = parseBlock(eventCode: eventCode, blockData: blockData)
            events.append(event)
            offset += blockSize
        }

        return events
    }

    /// Convenience static entry point for parsing a `GetEvent (0x9116)` buffer.
    public static func parse(_ data: Data) -> [CanonPTPEvent] {
        CanonEventParser().parse(data)
    }

    // MARK: - Block Decoders

    private func parseBlock(eventCode: UInt32, blockData: Data) -> CanonPTPEvent {
        let blockSize = blockData.count
        let blockReader = PTPBinaryReader(data: blockData)

        guard let knownCode = CanonPTPEventCode(rawValue: eventCode) else {
            return .unknown(code: eventCode, rawLength: blockSize)
        }

        switch knownCode {
        case .requestObjectTransfer:
            return parseRequestObjectTransfer(eventCode: eventCode, reader: blockReader, blockSize: blockSize)

        case .objectAddedEx:
            return parseObjectAddedEx(eventCode: eventCode, reader: blockReader, blockSize: blockSize)

        case .objectAddedEx64:
            return parseObjectAddedEx64(eventCode: eventCode, reader: blockReader, blockSize: blockSize)

        case .propValueChanged:
            return parsePropValueChanged(eventCode: eventCode, reader: blockReader, blockSize: blockSize)

        case .availListChanged:
            return parseAvailListChanged(eventCode: eventCode, reader: blockReader, blockSize: blockSize)
        }
    }

    private func parseRequestObjectTransfer(
        eventCode: UInt32,
        reader: PTPBinaryReader,
        blockSize: Int
    ) -> CanonPTPEvent {
        guard blockSize >= Offset.oiName + 1,
              let objectID = try? reader.readUInt32(at: Offset.oiHandle),
              let formatCode = try? reader.readUInt32(at: Offset.oiOFC),
              let size = try? reader.readUInt32(at: Offset.oiSize),
              let filename = try? reader.readNullTerminatedString(at: Offset.oiName, allowEOF: true)
        else {
            return .unknown(code: eventCode, rawLength: blockSize)
        }

        return .requestObjectTransfer(
            objectID: objectID,
            formatCode: formatCode,
            size: size,
            filename: filename
        )
    }

    private func parseObjectAddedEx(
        eventCode: UInt32,
        reader: PTPBinaryReader,
        blockSize: Int
    ) -> CanonPTPEvent {
        guard blockSize >= Offset.oaName + 1,
              let objectID = try? reader.readUInt32(at: Offset.oaHandle),
              let formatCode = try? reader.readUInt32(at: Offset.oaOFC),
              let size32 = try? reader.readUInt32(at: Offset.oaSize),
              let filename = try? reader.readNullTerminatedString(at: Offset.oaName, allowEOF: true)
        else {
            return .unknown(code: eventCode, rawLength: blockSize)
        }

        return .objectAdded(
            objectID: objectID,
            formatCode: formatCode,
            size: UInt64(size32),
            filename: filename
        )
    }

    private func parseObjectAddedEx64(
        eventCode: UInt32,
        reader: PTPBinaryReader,
        blockSize: Int
    ) -> CanonPTPEvent {
        guard blockSize >= Offset.oa64Name + 1,
              let objectID = try? reader.readUInt32(at: Offset.oa64Handle),
              let formatCode = try? reader.readUInt32(at: Offset.oa64OFC),
              let size64 = try? reader.readUInt64(at: Offset.oa64Size),
              let filename = try? reader.readNullTerminatedString(at: Offset.oa64Name, allowEOF: true)
        else {
            return .unknown(code: eventCode, rawLength: blockSize)
        }

        return .objectAdded(
            objectID: objectID,
            formatCode: formatCode,
            size: size64,
            filename: filename
        )
    }

    private func parsePropValueChanged(
        eventCode: UInt32,
        reader: PTPBinaryReader,
        blockSize: Int
    ) -> CanonPTPEvent {
        guard blockSize >= Offset.propValMinBlockSize,
              let propCode = try? reader.readUInt32(at: Offset.dpc),
              let value = try? reader.readUInt32(at: Offset.propValData)
        else {
            return .unknown(code: eventCode, rawLength: blockSize)
        }

        return .propValueChanged(propCode: propCode, value: value)
    }

    private func parseAvailListChanged(
        eventCode: UInt32,
        reader: PTPBinaryReader,
        blockSize: Int
    ) -> CanonPTPEvent {
        guard blockSize >= Offset.dpdData,
              let propCode = try? reader.readUInt32(at: Offset.dpc),
              let _ = try? reader.readUInt32(at: Offset.dpdType),
              let countU32 = try? reader.readUInt32(at: Offset.dpdCount)
        else {
            return .unknown(code: eventCode, rawLength: blockSize)
        }

        let payloadByteCount = blockSize - Offset.dpdData
        let neededBytes = UInt64(countU32) * 4
        guard neededBytes <= UInt64(payloadByteCount) else {
            return .unknown(code: eventCode, rawLength: blockSize)
        }

        let count = Int(countU32)
        var values: [UInt32] = []
        values.reserveCapacity(count)

        for index in 0..<count {
            let valueOffset = Offset.dpdData + (index * 4)
            guard let value = try? reader.readUInt32(at: valueOffset) else {
                return .unknown(code: eventCode, rawLength: blockSize)
            }
            values.append(value)
        }

        return .availListChanged(propCode: propCode, values: values)
    }
}
