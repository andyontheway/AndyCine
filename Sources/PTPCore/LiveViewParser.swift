import Foundation

public struct LiveViewPoint: Sendable, Equatable, Hashable {
    public let x: UInt32
    public let y: UInt32

    public init(x: UInt32, y: UInt32) {
        self.x = x
        self.y = y
    }
}

public struct LiveViewSize: Sendable, Equatable, Hashable {
    public let width: UInt32
    public let height: UInt32

    public init(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }
}

public struct LiveViewNormalizedRect: Sendable, Equatable, Hashable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct LiveViewAFRect: Sendable, Equatable, Hashable {
    public let x: UInt32
    public let y: UInt32
    public let width: UInt32
    public let height: UInt32
    public let coordinateWidth: UInt32
    public let coordinateHeight: UInt32

    public init(
        x: UInt32,
        y: UInt32,
        width: UInt32,
        height: UInt32,
        coordinateWidth: UInt32 = 0,
        coordinateHeight: UInt32 = 0
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.coordinateWidth = coordinateWidth
        self.coordinateHeight = coordinateHeight
    }

    public var isEmpty: Bool {
        width == 0 || height == 0
    }

    public var normalizedRect: LiveViewNormalizedRect? {
        guard coordinateWidth > 0, coordinateHeight > 0, width > 0, height > 0 else {
            return nil
        }
        return LiveViewNormalizedRect(
            x: Double(x) / Double(coordinateWidth),
            y: Double(y) / Double(coordinateHeight),
            width: Double(width) / Double(coordinateWidth),
            height: Double(height) / Double(coordinateHeight)
        )
    }
}

public struct LiveViewFrame: Sendable, Equatable {
    public let jpegData: Data
    public let afRect: LiveViewAFRect?
    public let zoomFactor: UInt32?
    public let zoomPosition: LiveViewPoint?
    public let coordinateSize: LiveViewSize?

    public init(
        jpegData: Data,
        afRect: LiveViewAFRect? = nil,
        zoomFactor: UInt32? = nil,
        zoomPosition: LiveViewPoint? = nil,
        coordinateSize: LiveViewSize? = nil
    ) {
        self.jpegData = jpegData
        self.afRect = afRect
        self.zoomFactor = zoomFactor
        self.zoomPosition = zoomPosition
        self.coordinateSize = coordinateSize
    }
}

public enum LiveViewParserError: Error, Sendable, Equatable {
    case missingJPEGData
}

public struct LiveViewParser: Sendable {
    // Canon EOS GetViewFinderData (0x9153) segment types
    private enum SegmentType {
        static let jpegData: UInt32 = 1
        static let zoomFactor: UInt32 = 4
        static let zoomPosition: UInt32 = 5
        static let coordinateSize: UInt32 = 7
        static let afFrame: UInt32 = 8
    }

    private static let headerSize = 8

    public init() {}

    public func parseFrame(_ data: Data) throws -> LiveViewFrame {
        guard data.count >= 2 else {
            throw LiveViewParserError.missingJPEGData
        }

        if data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0xD8 {
            return LiveViewFrame(jpegData: data)
        }

        let reader = PTPBinaryReader(data: data)
        var offset = 0
        var jpegData: Data?
        var zoomFactor: UInt32?
        var zoomPosition: LiveViewPoint?
        var coordinateSize: LiveViewSize?
        var rawAFRect: LiveViewAFRect?

        while offset + Self.headerSize <= data.count {
            guard let segmentSizeU32 = try? reader.readUInt32(at: offset),
                  let segmentType = try? reader.readUInt32(at: offset + 4) else {
                break
            }

            if segmentSizeU32 == 0 {
                break
            }

            guard segmentSizeU32 >= UInt32(Self.headerSize) else {
                break
            }

            let remaining = data.count - offset
            guard UInt64(segmentSizeU32) <= UInt64(remaining) else {
                break
            }

            let segmentSize = Int(segmentSizeU32)
            let payloadStart = data.startIndex + offset + Self.headerSize
            let payloadEnd = data.startIndex + offset + segmentSize
            let payload = data[payloadStart..<payloadEnd]

            switch segmentType {
            case SegmentType.jpegData:
                if !payload.isEmpty {
                    jpegData = Data(payload)
                }

            case SegmentType.zoomFactor:
                let payloadReader = PTPBinaryReader(data: payload)
                if let value = try? payloadReader.readUInt32(at: 0) {
                    zoomFactor = value
                }

            case SegmentType.zoomPosition:
                let payloadReader = PTPBinaryReader(data: payload)
                if let x = try? payloadReader.readUInt32(at: 0),
                   let y = try? payloadReader.readUInt32(at: 4) {
                    zoomPosition = LiveViewPoint(x: x, y: y)
                }

            case SegmentType.coordinateSize:
                let payloadReader = PTPBinaryReader(data: payload)
                if let width = try? payloadReader.readUInt32(at: 0),
                   let height = try? payloadReader.readUInt32(at: 4),
                   width > 0, height > 0 {
                    coordinateSize = LiveViewSize(width: width, height: height)
                }

            case SegmentType.afFrame:
                rawAFRect = decodeAFRect(from: payload, coordinateSize: coordinateSize)

            default:
                break
            }

            offset += segmentSize
        }

        guard let extractedJPEG = jpegData else {
            throw LiveViewParserError.missingJPEGData
        }

        let resolvedAFRect = resolveAFRect(rawAFRect, coordinateSize: coordinateSize)
        return LiveViewFrame(
            jpegData: extractedJPEG,
            afRect: resolvedAFRect,
            zoomFactor: zoomFactor,
            zoomPosition: zoomPosition,
            coordinateSize: coordinateSize
        )
    }

    public static func parseFrame(_ data: Data) throws -> LiveViewFrame {
        try LiveViewParser().parseFrame(data)
    }

    private func decodeAFRect(from payload: Data, coordinateSize: LiveViewSize?) -> LiveViewAFRect? {
        guard payload.count >= 16 else { return nil }
        let reader = PTPBinaryReader(data: payload)

        if payload.count >= 24,
           let v0 = try? reader.readUInt32(at: 0),
           let v1 = try? reader.readUInt32(at: 4),
           let v2 = try? reader.readUInt32(at: 8),
           let v3 = try? reader.readUInt32(at: 12),
           let v4 = try? reader.readUInt32(at: 16),
           let v5 = try? reader.readUInt32(at: 20),
           v0 > 0, v1 > 0, v4 > 0, v5 > 0,
           UInt64(v2) + UInt64(v4) <= UInt64(v0),
           UInt64(v3) + UInt64(v5) <= UInt64(v1) {
            return LiveViewAFRect(
                x: v2,
                y: v3,
                width: v4,
                height: v5,
                coordinateWidth: v0,
                coordinateHeight: v1
            )
        }

        guard let x = try? reader.readUInt32(at: 0),
              let y = try? reader.readUInt32(at: 4),
              let width = try? reader.readUInt32(at: 8),
              let height = try? reader.readUInt32(at: 12),
              width > 0, height > 0 else {
            return nil
        }

        return LiveViewAFRect(
            x: x,
            y: y,
            width: width,
            height: height,
            coordinateWidth: coordinateSize?.width ?? 0,
            coordinateHeight: coordinateSize?.height ?? 0
        )
    }

    private func resolveAFRect(_ rect: LiveViewAFRect?, coordinateSize: LiveViewSize?) -> LiveViewAFRect? {
        guard let rect, !rect.isEmpty else { return nil }
        if rect.coordinateWidth > 0 && rect.coordinateHeight > 0 {
            return rect
        }
        return LiveViewAFRect(
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
            coordinateWidth: coordinateSize?.width ?? 0,
            coordinateHeight: coordinateSize?.height ?? 0
        )
    }
}
