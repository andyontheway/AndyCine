import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import simd
import XCTest
@testable import MediaPipeline

final class MediaPipelineTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    func testCubeLUTParserValidSize17WithCustomDomain() throws {
        let cubeText = makeIdentityCubeText(
            dimension: 17,
            title: "Canon Warm 17",
            domainMin: SIMD3<Float>(0.05, 0.05, 0.05),
            domainMax: SIMD3<Float>(0.95, 0.95, 0.95)
        )

        let parsed = try CubeLUTParser.parseCubeText(cubeText)
        XCTAssertEqual(parsed.title, "Canon Warm 17")
        XCTAssertEqual(parsed.dimension, 17)
        XCTAssertEqual(parsed.domainMin, SIMD3<Float>(0.05, 0.05, 0.05))
        XCTAssertEqual(parsed.domainMax, SIMD3<Float>(0.95, 0.95, 0.95))
        XCTAssertTrue(parsed.hasCustomDomain)
        XCTAssertEqual(parsed.cubeData.count, 17 * 17 * 17 * 4 * MemoryLayout<Float>.size)
    }

    func testCubeLUTParserValidSize33FromFile() throws {
        let cubeText = makeIdentityCubeText(dimension: 33, title: "Cinema 33")
        let fileURL = tempDirectory.appendingPathComponent("Cinema33.cube")
        try cubeText.write(to: fileURL, atomically: true, encoding: .utf8)

        let parsed = try CubeLUTParser.parseCubeFile(at: fileURL)
        XCTAssertEqual(parsed.title, "Cinema 33")
        XCTAssertEqual(parsed.dimension, 33)
        XCTAssertFalse(parsed.hasCustomDomain)
        XCTAssertEqual(parsed.cubeData.count, 33 * 33 * 33 * 4 * MemoryLayout<Float>.size)
    }

    func testCubeLUTParserRejectsMalformedFiles() {
        XCTAssertThrowsError(try CubeLUTParser.parseCubeText("TITLE \"NoSize\"\n0.0 0.0 0.0\n")) { error in
            XCTAssertEqual(error as? CubeLUTParserError, .missingLUTSize)
        }

        XCTAssertThrowsError(try CubeLUTParser.parseCubeText("LUT_1D_SIZE 32\n0.0 0.0 0.0\n")) { error in
            XCTAssertEqual(error as? CubeLUTParserError, .unsupported1DLUT)
        }

        XCTAssertThrowsError(try CubeLUTParser.parseCubeText("LUT_3D_SIZE 1\n0.0 0.0 0.0\n")) { error in
            XCTAssertEqual(error as? CubeLUTParserError, .invalidLUTSize(1))
        }

        let badDomain = """
        LUT_3D_SIZE 2
        DOMAIN_MIN 1.0 1.0 1.0
        DOMAIN_MAX 0.0 0.0 0.0
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        XCTAssertThrowsError(try CubeLUTParser.parseCubeText(badDomain)) { error in
            XCTAssertEqual(error as? CubeLUTParserError, .invalidDomain)
        }

        let badCount = """
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 1.0 1.0
        """
        XCTAssertThrowsError(try CubeLUTParser.parseCubeText(badCount)) { error in
            XCTAssertEqual(error as? CubeLUTParserError, .entryCountMismatch(expected: 8, actual: 2))
        }

        let badEntry = """
        LUT_3D_SIZE 2
        0.0 abc 0.0
        """
        XCTAssertThrowsError(try CubeLUTParser.parseCubeText(badEntry)) { error in
            XCTAssertEqual(error as? CubeLUTParserError, .malformedEntry(line: 2))
        }
    }

    func testStyleColorEngineDiscoversStylesAndRendersStyledJPEG() throws {
        let lutsFolder = tempDirectory.appendingPathComponent("LUTs", isDirectory: true)
        try FileManager.default.createDirectory(at: lutsFolder, withIntermediateDirectories: true)

        let cubeURL = lutsFolder.appendingPathComponent("MyWarmLook.cube")
        try makeIdentityCubeText(dimension: 17, title: "MyWarmLook")
            .write(to: cubeURL, atomically: true, encoding: .utf8)

        let engine = StyleColorEngine()
        let styles = engine.loadAvailableStyles(documentsDirectory: tempDirectory)
        XCTAssertEqual(styles.count, 7)
        XCTAssertTrue(styles.contains { $0.name == "Film Classic" })
        XCTAssertTrue(styles.contains { $0.name == "MyWarmLook" })

        let sampleJPEG = try XCTUnwrap(makeSampleJPEGData(width: 128, height: 96, engine: engine))

        for style in styles {
            let renderedJPEG = engine.renderStyledJPEG(from: sampleJPEG, style: style, intensity: 0.75)
            let jpegData = try XCTUnwrap(renderedJPEG, "Failed JPEG render for style \(style.name)")
            XCTAssertGreaterThan(jpegData.count, 100)
            XCTAssertEqual(jpegData[0], 0xFF)
            XCTAssertEqual(jpegData[1], 0xD8)

            let renderedHEIF = engine.renderStyledHEIF(from: sampleJPEG, style: style, intensity: 0.75, quality: 0.85)
            let heifData = try XCTUnwrap(renderedHEIF, "Failed HEIF render for style \(style.name)")
            XCTAssertGreaterThan(heifData.count, 100)
            XCTAssertEqual(String(data: heifData[4..<8], encoding: .ascii), "ftyp")

            let compressed = try XCTUnwrap(
                engine.renderCompressedImage(from: sampleJPEG, style: style, intensity: 0.75)
            )
            XCTAssertTrue(compressed.isHEIF)
            XCTAssertEqual(compressed.fileExtension, "HEIC")
        }

        let ciSource = try XCTUnwrap(CIImage(data: sampleJPEG))
        let bwStyle = try XCTUnwrap(styles.first { $0.name == "B&W Contrast" })
        let halfBlended = engine.applyStyle(to: ciSource, style: bwStyle, intensity: 0.5)
        XCTAssertEqual(halfBlended.extent.size, ciSource.extent.size)
    }

    func testLiveViewVideoRecorderWritesValidHEVCFileWithFiveFrames() async throws {
        let bitrate1080p = LiveViewVideoRecorder.recommendedBitrate(width: 1920, height: 1080)
        XCTAssertTrue((8_000_000...12_000_000).contains(bitrate1080p))

        let outputURL = URL(fileURLWithPath: "/tmp/AndyCine_HEVC_Test_\(UUID().uuidString).mov")
        defer {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let engine = StyleColorEngine()
        let recorder = LiveViewVideoRecorder(ciContext: engine.ciContext)
        let filmStyle = try XCTUnwrap(ColorStyle.makeBuiltInStyles().first { $0.name == "Film Classic" })

        let startedURL = try await recorder.startRecording(
            to: outputURL,
            codec: .hevc,
            expectsRealTime: false
        )
        XCTAssertEqual(startedURL, outputURL)

        let frameRect = CGRect(x: 0, y: 0, width: 320, height: 240)
        for index in 0..<5 {
            let red = CGFloat(index) / 4.0
            let rawFrame = CIImage(color: CIColor(red: red, green: 0.4, blue: 0.8 - red * 0.5))
                .cropped(to: frameRect)
            let styledFrame = engine.applyStyle(to: rawFrame, style: filmStyle, intensity: 0.8)
            let timestamp = CMTime(value: CMTimeValue(index * 100), timescale: 3000)
            let appended = try await recorder.appendFrame(styledFrame, at: timestamp)
            XCTAssertTrue(appended)
        }

        let frameCount = await recorder.recordedFrameCount
        XCTAssertEqual(frameCount, 5)

        let finishedURL = try await recorder.stopRecording()
        XCTAssertEqual(finishedURL, outputURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: finishedURL.path))

        let attributes = try FileManager.default.attributesOfItem(atPath: finishedURL.path)
        let fileSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(fileSize, 0)

        let asset = AVURLAsset(url: finishedURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(videoTracks.count, 1)

        let formatDescriptions = try await videoTracks[0].load(.formatDescriptions)
        if let firstFormat = formatDescriptions.first {
            let subType = CMFormatDescriptionGetMediaSubType(firstFormat)
            XCTAssertEqual(subType, kCMVideoCodecType_HEVC)
        }

        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
    }

    private func makeIdentityCubeText(
        dimension: Int,
        title: String,
        domainMin: SIMD3<Float> = SIMD3<Float>(0, 0, 0),
        domainMax: SIMD3<Float> = SIMD3<Float>(1, 1, 1)
    ) -> String {
        var lines: [String] = []
        lines.reserveCapacity(dimension * dimension * dimension + 6)
        lines.append("# Generated test LUT")
        lines.append("TITLE \"\(title)\"")
        lines.append("LUT_3D_SIZE \(dimension)")
        lines.append(String(format: "DOMAIN_MIN %.4f %.4f %.4f", domainMin.x, domainMin.y, domainMin.z))
        lines.append(String(format: "DOMAIN_MAX %.4f %.4f %.4f", domainMax.x, domainMax.y, domainMax.z))

        let denom = Float(dimension - 1)
        for b in 0..<dimension {
            let bf = Float(b) / denom
            for g in 0..<dimension {
                let gf = Float(g) / denom
                for r in 0..<dimension {
                    let rf = Float(r) / denom
                    lines.append(String(format: "%.4f %.4f %.4f", rf, gf, bf))
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private func makeSampleJPEGData(
        width: Int,
        height: Int,
        engine: StyleColorEngine
    ) -> Data? {
        let image = CIImage(color: CIColor(red: 0.72, green: 0.48, blue: 0.31))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return engine.ciContext.jpegRepresentation(of: image, colorSpace: colorSpace, options: [:])
    }
}
