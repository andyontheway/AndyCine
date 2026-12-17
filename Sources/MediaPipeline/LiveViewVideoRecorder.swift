import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

public enum LiveViewVideoCodec: Sendable, Equatable {
    case h264
    case hevc

    public var avCodecType: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        }
    }
}

public enum LiveViewVideoRecorderError: Error, LocalizedError, Sendable, Equatable {
    case alreadyRecording
    case notRecording
    case noFramesRecorded
    case writerInitializationFailed(String)
    case pixelBufferAllocationFailed
    case finishWritingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "Đang trong phiên quay video Live View."
        case .notRecording:
            return "Chưa bắt đầu phiên quay video Live View."
        case .noFramesRecorded:
            return "Chưa ghi được khung hình nào từ Live View."
        case .writerInitializationFailed(let reason):
            return "Không thể khởi tạo AVAssetWriter: \(reason)"
        case .pixelBufferAllocationFailed:
            return "Không thể cấp phát CVPixelBuffer cho khung hình video."
        case .finishWritingFailed(let reason):
            return "Hoàn tất ghi video thất bại: \(reason)"
        }
    }
}

public actor LiveViewVideoRecorder {
    private let ciContext: CIContext
    private let colorSpace: CGColorSpace

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    private var outputURL: URL?
    private var codec: LiveViewVideoCodec = .hevc
    private var targetBitrateOverride: Int?
    private var expectsRealTime: Bool = true
    private var targetWidth: Int = 0
    private var targetHeight: Int = 0
    private var sessionStarted: Bool = false
    private var lastPresentationTime: CMTime = .invalid

    public private(set) var isRecording: Bool = false
    public private(set) var recordedFrameCount: Int = 0

    public init(ciContext: CIContext = StyleColorEngine.shared.ciContext) {
        self.ciContext = ciContext
        self.colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    public func startRecording(
        to url: URL? = nil,
        codec: LiveViewVideoCodec = .hevc,
        averageBitRate: Int? = nil,
        expectsRealTime: Bool = true
    ) throws -> URL {
        guard !isRecording else {
            throw LiveViewVideoRecorderError.alreadyRecording
        }

        let targetURL = url ?? makeDefaultOutputURL()
        let parentDir = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.removeItem(at: targetURL)
        }

        self.outputURL = targetURL
        self.codec = codec
        self.targetBitrateOverride = averageBitRate
        self.expectsRealTime = expectsRealTime
        self.targetWidth = 0
        self.targetHeight = 0
        self.sessionStarted = false
        self.lastPresentationTime = .invalid
        self.recordedFrameCount = 0
        self.isRecording = true

        return targetURL
    }

    public static func recommendedBitrate(width: Int, height: Int) -> Int {
        let pixels = max(1, width * height)
        let reference1080pPixels = 1920 * 1080
        let scaled = Int((Double(pixels) / Double(reference1080pPixels)) * 10_000_000.0)
        return min(max(scaled, 2_500_000), 12_000_000)
    }

    @discardableResult
    public func appendFrame(
        _ ciImage: CIImage,
        at presentationTime: CMTime? = nil
    ) async throws -> Bool {
        guard isRecording, let outputURL else {
            throw LiveViewVideoRecorderError.notRecording
        }

        let extent = ciImage.extent
        guard extent.width >= 2, extent.height >= 2 else {
            return false
        }

        if assetWriter == nil {
            let evenWidth = max(2, Int(extent.width.rounded()) & ~1)
            let evenHeight = max(2, Int(extent.height.rounded()) & ~1)
            try setupWriter(url: outputURL, width: evenWidth, height: evenHeight)
        }

        guard let writer = assetWriter,
              let input = videoInput,
              let adaptor = pixelBufferAdaptor else {
            return false
        }

        let timestamp = presentationTime ?? CMClockGetTime(CMClockGetHostTimeClock())
        if lastPresentationTime.isValid && CMTimeCompare(timestamp, lastPresentationTime) <= 0 {
            return false
        }

        if !sessionStarted {
            guard writer.startWriting() else {
                let message = writer.error?.localizedDescription ?? "Unknown AVAssetWriter start error"
                resetState(removeFile: true)
                throw LiveViewVideoRecorderError.writerInitializationFailed(message)
            }
            writer.startSession(atSourceTime: timestamp)
            sessionStarted = true
        }

        if !input.isReadyForMoreMediaData {
            if expectsRealTime {
                return false
            }
            var waitCount = 0
            while !input.isReadyForMoreMediaData && waitCount < 50 {
                try await Task.sleep(nanoseconds: 2_000_000)
                waitCount += 1
            }
            guard input.isReadyForMoreMediaData else {
                return false
            }
        }

        let pixelBuffer = try createPixelBuffer(from: adaptor)
        renderImage(ciImage, into: pixelBuffer)

        let appended = adaptor.append(pixelBuffer, withPresentationTime: timestamp)
        if appended {
            lastPresentationTime = timestamp
            recordedFrameCount += 1
        }
        return appended
    }

    public func stopRecording() async throws -> URL {
        guard isRecording, let finalURL = outputURL else {
            throw LiveViewVideoRecorderError.notRecording
        }

        guard let writer = assetWriter, let input = videoInput, sessionStarted, recordedFrameCount > 0 else {
            resetState(removeFile: true)
            throw LiveViewVideoRecorderError.noFramesRecorded
        }

        input.markAsFinished()
        await writer.finishWriting()

        let status = writer.status
        let writerError = writer.error
        resetState(removeFile: status != .completed)

        guard status == .completed else {
            let reason = writerError?.localizedDescription ?? "AVAssetWriter status=\(status.rawValue)"
            throw LiveViewVideoRecorderError.finishWritingFailed(reason)
        }

        return finalURL
    }

    public func cancelRecording() {
        assetWriter?.cancelWriting()
        resetState(removeFile: true)
    }

    private func setupWriter(url: URL, width: Int, height: Int) throws {
        let fileType: AVFileType = url.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        } catch {
            throw LiveViewVideoRecorderError.writerInitializationFailed(error.localizedDescription)
        }

        let bitrate = targetBitrateOverride ?? Self.recommendedBitrate(width: width, height: height)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec.avCodecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate
            ]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = expectsRealTime

        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: bufferAttributes
        )

        guard writer.canAdd(input) else {
            throw LiveViewVideoRecorderError.writerInitializationFailed("Không thể thêm AVAssetWriterInput.")
        }

        writer.add(input)
        self.assetWriter = writer
        self.videoInput = input
        self.pixelBufferAdaptor = adaptor
        self.targetWidth = width
        self.targetHeight = height
    }

    private func createPixelBuffer(
        from adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool {
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            if status == kCVReturnSuccess, let buffer = pixelBuffer {
                return buffer
            }
        }

        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            targetWidth,
            targetHeight,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            throw LiveViewVideoRecorderError.pixelBufferAllocationFailed
        }
        return buffer
    }

    private func renderImage(_ ciImage: CIImage, into pixelBuffer: CVPixelBuffer) {
        let targetRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        let extent = ciImage.extent
        let scaleX = targetRect.width / max(1, extent.width)
        let scaleY = targetRect.height / max(1, extent.height)
        let transformed = ciImage.transformed(
            by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
                .scaledBy(x: scaleX, y: scaleY)
        )
        ciContext.render(transformed, to: pixelBuffer, bounds: targetRect, colorSpace: colorSpace)
    }

    private func makeDefaultOutputURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let filename = "AndyCine_\(formatter.string(from: Date())).mov"
        return docs.appendingPathComponent(filename)
    }

    private func resetState(removeFile: Bool) {
        if removeFile, let url = outputURL {
            try? FileManager.default.removeItem(at: url)
        }
        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        outputURL = nil
        targetWidth = 0
        targetHeight = 0
        sessionStarted = false
        lastPresentationTime = .invalid
        isRecording = false
    }
}
