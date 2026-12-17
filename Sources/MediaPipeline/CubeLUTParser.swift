import Foundation
import simd

public struct CubeLUTData: Sendable, Equatable {
    public let title: String?
    public let dimension: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    public let cubeData: Data

    public var hasCustomDomain: Bool {
        domainMin != SIMD3<Float>(0, 0, 0) || domainMax != SIMD3<Float>(1, 1, 1)
    }

    public init(
        title: String?,
        dimension: Int,
        domainMin: SIMD3<Float>,
        domainMax: SIMD3<Float>,
        cubeData: Data
    ) {
        self.title = title
        self.dimension = dimension
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.cubeData = cubeData
    }
}

public enum CubeLUTParserError: Error, LocalizedError, Sendable, Equatable {
    case unreadableFile(String)
    case unsupported1DLUT
    case missingLUTSize
    case invalidLUTSize(Int)
    case invalidDomain
    case malformedEntry(line: Int)
    case entryCountMismatch(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let path):
            return "Không thể đọc tệp LUT tại \(path)."
        case .unsupported1DLUT:
            return "Chỉ hỗ trợ 3D LUT (LUT_3D_SIZE), không hỗ trợ 1D LUT."
        case .missingLUTSize:
            return "Tệp .cube thiếu khai báo LUT_3D_SIZE."
        case .invalidLUTSize(let size):
            return "Kích thước LUT_3D_SIZE không hợp lệ: \(size)."
        case .invalidDomain:
            return "Giá trị DOMAIN_MIN / DOMAIN_MAX không hợp lệ."
        case .malformedEntry(let line):
            return "Dòng dữ liệu LUT không hợp lệ tại dòng \(line)."
        case .entryCountMismatch(let expected, let actual):
            return "Số điểm màu LUT không khớp (cần \(expected), nhận được \(actual))."
        }
    }
}

public struct CubeLUTParser: Sendable {
    public static let minSupportedSize = 2
    public static let maxSupportedSize = 65

    public init() {}

    public static func parseCubeFile(at url: URL) throws -> CubeLUTData {
        guard let data = try? Data(contentsOf: url) else {
            throw CubeLUTParserError.unreadableFile(url.path)
        }
        return try parseCubeData(data)
    }

    public static func parseCubeData(_ data: Data) throws -> CubeLUTData {
        guard let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .ascii)
            ?? String(data: data, encoding: .isoLatin1) else {
            throw CubeLUTParserError.unreadableFile("<memory>")
        }
        return try parseCubeText(text)
    }

    public static func parseCubeText(_ text: String) throws -> CubeLUTData {
        var title: String?
        var lutSize: Int?
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var floats: [Float] = []
        var lineNumber = 0

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            lineNumber += 1
            let trimmed = stripComment(from: rawLine).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("TITLE") {
                title = extractTitle(from: trimmed)
                continue
            }

            if trimmed.hasPrefix("LUT_1D_SIZE") {
                throw CubeLUTParserError.unsupported1DLUT
            }

            if trimmed.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 2, let parsedSize = Int(parts[1]) else {
                    throw CubeLUTParserError.invalidLUTSize(0)
                }
                guard parsedSize >= minSupportedSize, parsedSize <= maxSupportedSize else {
                    throw CubeLUTParserError.invalidLUTSize(parsedSize)
                }
                lutSize = parsedSize
                floats.reserveCapacity(parsedSize * parsedSize * parsedSize * 4)
                continue
            }

            if trimmed.hasPrefix("DOMAIN_MIN") {
                domainMin = try parseTriple(from: trimmed, skipKeyword: true, line: lineNumber)
                continue
            }

            if trimmed.hasPrefix("DOMAIN_MAX") {
                domainMax = try parseTriple(from: trimmed, skipKeyword: true, line: lineNumber)
                continue
            }

            if trimmed.hasPrefix("LUT_3D_INPUT_RANGE") || trimmed.hasPrefix("LUT_1D_INPUT_RANGE") {
                continue
            }

            let rgb = try parseTriple(from: trimmed, skipKeyword: false, line: lineNumber)
            floats.append(rgb.x)
            floats.append(rgb.y)
            floats.append(rgb.z)
            floats.append(1.0)
        }

        guard let dimension = lutSize else {
            throw CubeLUTParserError.missingLUTSize
        }

        guard domainMax.x > domainMin.x,
              domainMax.y > domainMin.y,
              domainMax.z > domainMin.z else {
            throw CubeLUTParserError.invalidDomain
        }

        let expectedEntries = dimension * dimension * dimension
        let actualEntries = floats.count / 4
        guard actualEntries == expectedEntries else {
            throw CubeLUTParserError.entryCountMismatch(expected: expectedEntries, actual: actualEntries)
        }

        let cubeData = floats.withUnsafeBufferPointer { buffer in
            Data(buffer: buffer)
        }

        return CubeLUTData(
            title: title,
            dimension: dimension,
            domainMin: domainMin,
            domainMax: domainMax,
            cubeData: cubeData
        )
    }

    private static func stripComment(from line: Substring) -> Substring {
        if let hashIndex = line.firstIndex(of: "#") {
            return line[..<hashIndex]
        }
        return line
    }

    private static func extractTitle(from line: String) -> String? {
        let remainder = line.dropFirst("TITLE".count).trimmingCharacters(in: .whitespaces)
        if remainder.hasPrefix("\"") && remainder.hasSuffix("\"") && remainder.count >= 2 {
            return String(remainder.dropFirst().dropLast())
        }
        return remainder.isEmpty ? nil : remainder
    }

    private static func parseTriple(
        from line: String,
        skipKeyword: Bool,
        line lineNumber: Int
    ) throws -> SIMD3<Float> {
        let parts = line.split(whereSeparator: \.isWhitespace)
        let startIndex = skipKeyword ? 1 : 0
        guard parts.count >= startIndex + 3,
              let r = Float(parts[startIndex]),
              let g = Float(parts[startIndex + 1]),
              let b = Float(parts[startIndex + 2]),
              r.isFinite, g.isFinite, b.isFinite else {
            throw skipKeyword ? CubeLUTParserError.invalidDomain : CubeLUTParserError.malformedEntry(line: lineNumber)
        }
        return SIMD3<Float>(r, g, b)
    }
}
