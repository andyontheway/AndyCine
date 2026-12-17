import Foundation
import PTPCore

public enum StandardPTPOpcode: UInt16, Sendable, Equatable, Hashable, CaseIterable {
    case getStorageIDs = 0x1004
    case getObjectHandles = 0x1007
    case getObjectInfo = 0x1008
    case getObject = 0x1009
    case getThumb = 0x100A
    case getPartialObject = 0x101B
}

public enum PTPObjectFormat: UInt16, Sendable, Equatable, Hashable, CaseIterable {
    case association = 0x3001
    case exifJPEG = 0x3801
    case canonCRW = 0xB101
    case canonCR2 = 0xB103
    case canonCR3 = 0xB108
}

public enum PTPGetObjectHandlesParam {
    public static let allStorage: UInt32 = 0xFFFF_FFFF
    public static let allFormats: UInt32 = 0x0000_0000
    public static let allAssociations: UInt32 = 0x0000_0000
}

public enum CardBrowserError: Error, LocalizedError, Sendable, Equatable {
    case malformedUInt32Array(byteCount: Int)
    case malformedObjectInfo(byteCount: Int)
    case malformedPTPString

    public var errorDescription: String? {
        switch self {
        case .malformedUInt32Array(let byteCount):
            return "Dữ liệu mảng UInt32 PTP không hợp lệ (\(byteCount) bytes)."
        case .malformedObjectInfo(let byteCount):
            return "Dữ liệu PTP ObjectInfo không hợp lệ (\(byteCount) bytes)."
        case .malformedPTPString:
            return "Chuỗi UTF-16 PTP không hợp lệ."
        }
    }
}

public struct PTPObjectInfo: Sendable, Equatable, Hashable {
    public let storageID: UInt32
    public let objectFormat: UInt16
    public let protectionStatus: UInt16
    public let objectSize: UInt32
    public let thumbFormat: UInt16
    public let thumbSize: UInt32
    public let thumbWidth: UInt32
    public let thumbHeight: UInt32
    public let imageWidth: UInt32
    public let imageHeight: UInt32
    public let imageBitDepth: UInt32
    public let parentObject: UInt32
    public let associationType: UInt16
    public let associationDesc: UInt32
    public let sequenceNumber: UInt32
    public let filename: String
    public let captureDate: String
    public let modificationDate: String

    public var isFolder: Bool {
        objectFormat == PTPObjectFormat.association.rawValue
    }
}

public struct CardMediaItem: Sendable, Equatable, Hashable, Identifiable {
    public var id: UInt32 { objectHandle }
    public let objectHandle: UInt32
    public let storageID: UInt32
    public let filename: String
    public let objectFormat: UInt16
    public let fileSize: UInt64
    public let imageWidth: UInt32
    public let imageHeight: UInt32
    public let captureDate: String

    public init(
        objectHandle: UInt32,
        storageID: UInt32,
        filename: String,
        objectFormat: UInt16,
        fileSize: UInt64,
        imageWidth: UInt32,
        imageHeight: UInt32,
        captureDate: String
    ) {
        self.objectHandle = objectHandle
        self.storageID = storageID
        self.filename = filename
        self.objectFormat = objectFormat
        self.fileSize = fileSize
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.captureDate = captureDate
    }

    public var isRAW: Bool {
        let lower = filename.lowercased()
        if lower.hasSuffix(".cr3") || lower.hasSuffix(".cr2") || lower.hasSuffix(".crw") {
            return true
        }
        return objectFormat == PTPObjectFormat.canonCR3.rawValue
            || objectFormat == PTPObjectFormat.canonCR2.rawValue
            || objectFormat == PTPObjectFormat.canonCRW.rawValue
    }

    public var isJPEG: Bool {
        !isRAW && (
            filename.lowercased().hasSuffix(".jpg")
            || filename.lowercased().hasSuffix(".jpeg")
            || objectFormat == PTPObjectFormat.exifJPEG.rawValue
        )
    }

    public var formatBadge: String {
        if filename.lowercased().hasSuffix(".cr3") || objectFormat == PTPObjectFormat.canonCR3.rawValue {
            return "CR3"
        }
        if isRAW {
            return "RAW"
        }
        return "JPG"
    }

    public var formattedSize: String {
        let megabytes = Double(fileSize) / 1_048_576.0
        if megabytes >= 1.0 {
            return String(format: "%.1f MB", megabytes)
        }
        let kilobytes = Double(fileSize) / 1_024.0
        return String(format: "%.0f KB", kilobytes)
    }
}

public actor CardBrowserService {
    private let session: CanonPTPSession
    private var thumbnailCache: [UInt32: Data] = [:]

    public init(session: CanonPTPSession) {
        self.session = session
    }

    public func fetchStorageIDs() async throws -> [UInt32] {
        let response = try await session.sendPTPCommand(
            opcode: StandardPTPOpcode.getStorageIDs.rawValue,
            params: [],
            outData: nil
        )
        return try Self.unpackUInt32Array(response.data)
    }

    public func fetchObjectHandles(
        storageID: UInt32,
        formatCode: UInt32 = PTPGetObjectHandlesParam.allFormats,
        associationHandle: UInt32 = PTPGetObjectHandlesParam.allAssociations
    ) async throws -> [UInt32] {
        let response = try await session.sendPTPCommand(
            opcode: StandardPTPOpcode.getObjectHandles.rawValue,
            params: [storageID, formatCode, associationHandle],
            outData: nil
        )
        return try Self.unpackUInt32Array(response.data)
    }

    public func fetchObjectInfo(handle: UInt32) async throws -> PTPObjectInfo {
        let response = try await session.sendPTPCommand(
            opcode: StandardPTPOpcode.getObjectInfo.rawValue,
            params: [handle],
            outData: nil,
            verboseLog: false
        )
        return try Self.unpackObjectInfo(response.data)
    }

    public func fetchMediaItems() async throws -> [CardMediaItem] {
        let storageIDs = try await fetchStorageIDs()
        guard !storageIDs.isEmpty else { return [] }

        var items: [CardMediaItem] = []
        var succeededAnyStorage = false
        var lastStorageError: Error?

        for storageID in storageIDs {
            do {
                let handles = try await fetchObjectHandles(storageID: storageID)
                succeededAnyStorage = true

                for handle in handles {
                    try Task.checkCancellation()
                    let info = try await fetchObjectInfo(handle: handle)
                    guard !info.isFolder, Self.isSupportedMedia(info) else {
                        continue
                    }

                    let resolvedName = info.filename.isEmpty
                        ? Self.fallbackFilename(handle: handle, format: info.objectFormat)
                        : info.filename

                    items.append(
                        CardMediaItem(
                            objectHandle: handle,
                            storageID: info.storageID == 0 ? storageID : info.storageID,
                            filename: resolvedName,
                            objectFormat: info.objectFormat,
                            fileSize: UInt64(info.objectSize),
                            imageWidth: info.imageWidth,
                            imageHeight: info.imageHeight,
                            captureDate: info.captureDate
                        )
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastStorageError = error
            }
        }

        if !succeededAnyStorage, let lastStorageError {
            throw lastStorageError
        }

        return items.sorted { lhs, rhs in
            if lhs.captureDate != rhs.captureDate {
                return lhs.captureDate > rhs.captureDate
            }
            return lhs.objectHandle > rhs.objectHandle
        }
    }

    public func fetchThumbnail(for handle: UInt32) async throws -> Data {
        if let cached = thumbnailCache[handle] {
            return cached
        }

        let response = try await session.sendPTPCommand(
            opcode: StandardPTPOpcode.getThumb.rawValue,
            params: [handle],
            outData: nil,
            verboseLog: false
        )

        if !response.data.isEmpty {
            thumbnailCache[handle] = response.data
        }
        return response.data
    }

    public func downloadOriginalData(
        for item: CardMediaItem,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> Data {
        try await session.downloadPartialObject(
            objectID: item.objectHandle,
            expectedSize: item.fileSize,
            onProgress: onProgress
        )
    }

    public func downloadOriginalToFile(
        for item: CardMediaItem,
        directory: URL? = nil,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> URL {
        let baseDir = directory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let sanitized = (item.filename as NSString).lastPathComponent
        let filename = sanitized.isEmpty
            ? Self.fallbackFilename(handle: item.objectHandle, format: item.objectFormat)
            : sanitized
        let destinationURL = baseDir.appendingPathComponent(filename)

        _ = try await session.downloadPartialObjectToFile(
            objectID: item.objectHandle,
            expectedSize: item.fileSize,
            destinationURL: destinationURL,
            onProgress: onProgress
        )
        return destinationURL
    }

    public func clearThumbnailCache() {
        thumbnailCache.removeAll()
    }

    public static func unpackUInt32Array(_ data: Data) throws -> [UInt32] {
        guard data.count >= 4 else {
            if data.isEmpty { return [] }
            throw CardBrowserError.malformedUInt32Array(byteCount: data.count)
        }

        var reader = PTPBinaryReader(data: data)
        let count = try reader.readUInt32()
        let requiredBytes = UInt64(count) * 4
        guard requiredBytes <= UInt64(reader.remainingCount) else {
            throw CardBrowserError.malformedUInt32Array(byteCount: data.count)
        }

        var result: [UInt32] = []
        result.reserveCapacity(Int(count))
        for _ in 0..<Int(count) {
            result.append(try reader.readUInt32())
        }
        return result
    }

    public static func unpackPTPString(from reader: inout PTPBinaryReader) throws -> String {
        guard reader.remainingCount >= 1 else {
            throw CardBrowserError.malformedPTPString
        }

        let lengthBytes = try reader.readBytes(1)
        let ucs2Count = Int(lengthBytes[lengthBytes.startIndex])
        if ucs2Count == 0 {
            return ""
        }

        guard reader.remainingCount >= ucs2Count * 2 else {
            throw CardBrowserError.malformedPTPString
        }

        var codeUnits: [UInt16] = []
        codeUnits.reserveCapacity(ucs2Count)
        for _ in 0..<ucs2Count {
            codeUnits.append(try reader.readUInt16())
        }

        if codeUnits.last == 0 {
            codeUnits.removeLast()
        }
        return String(decoding: codeUnits, as: UTF16.self)
    }

    public static func unpackObjectInfo(_ data: Data) throws -> PTPObjectInfo {
        guard data.count >= 52 else {
            throw CardBrowserError.malformedObjectInfo(byteCount: data.count)
        }

        var reader = PTPBinaryReader(data: data)
        let storageID = try reader.readUInt32()
        let objectFormat = try reader.readUInt16()
        let protectionStatus = try reader.readUInt16()
        let objectSize = try reader.readUInt32()
        let thumbFormat = try reader.readUInt16()
        let thumbSize = try reader.readUInt32()
        let thumbWidth = try reader.readUInt32()
        let thumbHeight = try reader.readUInt32()
        let imageWidth = try reader.readUInt32()
        let imageHeight = try reader.readUInt32()
        let imageBitDepth = try reader.readUInt32()
        let parentObject = try reader.readUInt32()
        let associationType = try reader.readUInt16()
        let associationDesc = try reader.readUInt32()
        let sequenceNumber = try reader.readUInt32()

        let filename = reader.remainingCount > 0 ? (try? unpackPTPString(from: &reader)) ?? "" : ""
        let captureDate = reader.remainingCount > 0 ? (try? unpackPTPString(from: &reader)) ?? "" : ""
        let modificationDate = reader.remainingCount > 0 ? (try? unpackPTPString(from: &reader)) ?? "" : ""

        return PTPObjectInfo(
            storageID: storageID,
            objectFormat: objectFormat,
            protectionStatus: protectionStatus,
            objectSize: objectSize,
            thumbFormat: thumbFormat,
            thumbSize: thumbSize,
            thumbWidth: thumbWidth,
            thumbHeight: thumbHeight,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            imageBitDepth: imageBitDepth,
            parentObject: parentObject,
            associationType: associationType,
            associationDesc: associationDesc,
            sequenceNumber: sequenceNumber,
            filename: filename,
            captureDate: captureDate,
            modificationDate: modificationDate
        )
    }

    private static func isSupportedMedia(_ info: PTPObjectInfo) -> Bool {
        let lower = info.filename.lowercased()
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
            || lower.hasSuffix(".cr3") || lower.hasSuffix(".cr2") || lower.hasSuffix(".crw") {
            return true
        }
        return info.objectFormat == PTPObjectFormat.exifJPEG.rawValue
            || info.objectFormat == PTPObjectFormat.canonCR3.rawValue
            || info.objectFormat == PTPObjectFormat.canonCR2.rawValue
            || info.objectFormat == PTPObjectFormat.canonCRW.rawValue
    }

    private static func fallbackFilename(handle: UInt32, format: UInt16) -> String {
        switch format {
        case PTPObjectFormat.canonCR3.rawValue:
            return String(format: "IMG_%08X.CR3", handle)
        case PTPObjectFormat.canonCR2.rawValue:
            return String(format: "IMG_%08X.CR2", handle)
        default:
            return String(format: "IMG_%08X.JPG", handle)
        }
    }
}
