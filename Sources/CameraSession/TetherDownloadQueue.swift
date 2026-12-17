import Foundation
import MediaPipeline
import PTPCore

public enum TetherDownloadPriority: Int, Sendable, Equatable, Comparable {
    case high = 0
    case low = 1

    public static func < (lhs: TetherDownloadPriority, rhs: TetherDownloadPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum TetherMediaKind: Sendable, Equatable {
    case jpeg
    case raw
}

public struct TetherDownloadItem: Sendable, Equatable {
    public let objectID: UInt32
    public let formatCode: UInt32
    public let expectedSize: UInt64
    public let filename: String
    public let kind: TetherMediaKind
    public let requiresTransferComplete: Bool

    public var priority: TetherDownloadPriority {
        switch kind {
        case .jpeg: return .high
        case .raw: return .low
        }
    }

    public init(
        objectID: UInt32,
        formatCode: UInt32,
        expectedSize: UInt64,
        filename: String,
        kind: TetherMediaKind,
        requiresTransferComplete: Bool
    ) {
        self.objectID = objectID
        self.formatCode = formatCode
        self.expectedSize = expectedSize
        self.filename = filename
        self.kind = kind
        self.requiresTransferComplete = requiresTransferComplete
    }
}

public struct DownloadedRAWFile: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let objectID: UInt32
    public let filename: String
    public let fileURL: URL
    public let byteCount: UInt64
    public let transferDurationMs: Double
    public let savedAt: Date

    public init(
        id: UUID = UUID(),
        objectID: UInt32,
        filename: String,
        fileURL: URL,
        byteCount: UInt64,
        transferDurationMs: Double,
        savedAt: Date = Date()
    ) {
        self.id = id
        self.objectID = objectID
        self.filename = filename
        self.fileURL = fileURL
        self.byteCount = byteCount
        self.transferDurationMs = transferDurationMs
        self.savedAt = savedAt
    }
}

public struct SavedStyledJPEG: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let objectID: UInt32
    public let originalFilename: String
    public let styledFilename: String
    public let fileURL: URL
    public let styleName: String
    public let isHEIF: Bool
    public let byteCount: Int
    public let savedAt: Date

    public init(
        id: UUID = UUID(),
        objectID: UInt32,
        originalFilename: String,
        styledFilename: String,
        fileURL: URL,
        styleName: String,
        isHEIF: Bool = true,
        byteCount: Int,
        savedAt: Date = Date()
    ) {
        self.id = id
        self.objectID = objectID
        self.originalFilename = originalFilename
        self.styledFilename = styledFilename
        self.fileURL = fileURL
        self.styleName = styleName
        self.isHEIF = isHEIF
        self.byteCount = byteCount
        self.savedAt = savedAt
    }
}

public struct TetherDownloadProgress: Sendable, Equatable {
    public let completedRAWCount: Int
    public let totalRAWCount: Int
    public let activeRAWFilename: String?
    public let activeRAWBytesReceived: UInt64
    public let activeRAWExpectedBytes: UInt64
    public let pendingJPEGCount: Int
    public let pendingRAWCount: Int

    public static let idle = TetherDownloadProgress(
        completedRAWCount: 0,
        totalRAWCount: 0,
        activeRAWFilename: nil,
        activeRAWBytesReceived: 0,
        activeRAWExpectedBytes: 0,
        pendingJPEGCount: 0,
        pendingRAWCount: 0
    )

    public var isDownloadingRAW: Bool {
        activeRAWFilename != nil || pendingRAWCount > 0
    }

    public var currentRAWIndex: Int {
        guard totalRAWCount > 0 else { return 0 }
        if activeRAWFilename != nil {
            return min(completedRAWCount + 1, totalRAWCount)
        }
        return min(completedRAWCount, totalRAWCount)
    }

    public var activeFileFraction: Double {
        guard activeRAWExpectedBytes > 0 else { return 0 }
        return min(1.0, Double(activeRAWBytesReceived) / Double(activeRAWExpectedBytes))
    }

    public var overallFraction: Double {
        guard totalRAWCount > 0 else { return 0 }
        let completed = Double(completedRAWCount)
        let activeContribution = activeRAWFilename != nil ? activeFileFraction : 0
        return min(1.0, (completed + activeContribution) / Double(totalRAWCount))
    }

    public init(
        completedRAWCount: Int,
        totalRAWCount: Int,
        activeRAWFilename: String?,
        activeRAWBytesReceived: UInt64,
        activeRAWExpectedBytes: UInt64,
        pendingJPEGCount: Int,
        pendingRAWCount: Int
    ) {
        self.completedRAWCount = completedRAWCount
        self.totalRAWCount = totalRAWCount
        self.activeRAWFilename = activeRAWFilename
        self.activeRAWBytesReceived = activeRAWBytesReceived
        self.activeRAWExpectedBytes = activeRAWExpectedBytes
        self.pendingJPEGCount = pendingJPEGCount
        self.pendingRAWCount = pendingRAWCount
    }
}

public protocol TetherTransferExecutor: Sendable {
    func fetchPartialObjectChunk(objectID: UInt32, offset: UInt32, maxBytes: UInt32) async throws -> Data
    func sendTransferComplete(objectID: UInt32) async throws
    func sendCancelTransfer(objectID: UInt32) async
    func logTransfer(_ message: String) async
}

public actor TetherDownloadQueue {
    public static let defaultChunkSize: UInt32 = 1_048_576

    private let executor: any TetherTransferExecutor
    private let rawStorageDirectory: URL
    private let chunkSize: UInt32
    private let styleEngine: StyleColorEngine

    private var autoSaveStyledCopy: Bool = false
    private var activeStyle: ColorStyle = .original
    private var activeStyleIntensity: Float = 1.0

    private var highPriorityQueue: [TetherDownloadItem] = []
    private var lowPriorityQueue: [TetherDownloadItem] = []
    private var queuedOrCompletedObjectIDs: Set<UInt32> = []

    private var isProcessing: Bool = false
    private var workerTask: Task<Void, Never>?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    private var completedRAWCount: Int = 0
    private var totalRAWCount: Int = 0
    private var activeRAWFilename: String?
    private var activeRAWBytesReceived: UInt64 = 0
    private var activeRAWExpectedBytes: UInt64 = 0

    private let jpegContinuation: AsyncStream<CapturedJPEG>.Continuation
    private let styledCopyContinuation: AsyncStream<SavedStyledJPEG>.Continuation
    private let rawFileContinuation: AsyncStream<DownloadedRAWFile>.Continuation
    private let progressContinuation: AsyncStream<TetherDownloadProgress>.Continuation

    public nonisolated let capturedImages: AsyncStream<CapturedJPEG>
    public nonisolated let savedStyledCopies: AsyncStream<SavedStyledJPEG>
    public nonisolated let downloadedRAWFiles: AsyncStream<DownloadedRAWFile>
    public nonisolated let progressUpdates: AsyncStream<TetherDownloadProgress>

    public init(
        executor: any TetherTransferExecutor,
        rawStorageDirectory: URL? = nil,
        chunkSize: UInt32 = TetherDownloadQueue.defaultChunkSize,
        styleEngine: StyleColorEngine = .shared
    ) {
        self.executor = executor
        self.rawStorageDirectory = rawStorageDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.chunkSize = max(1, chunkSize)
        self.styleEngine = styleEngine

        var jpegCont: AsyncStream<CapturedJPEG>.Continuation!
        self.capturedImages = AsyncStream { jpegCont = $0 }
        self.jpegContinuation = jpegCont

        var styledCont: AsyncStream<SavedStyledJPEG>.Continuation!
        self.savedStyledCopies = AsyncStream { styledCont = $0 }
        self.styledCopyContinuation = styledCont

        var rawCont: AsyncStream<DownloadedRAWFile>.Continuation!
        self.downloadedRAWFiles = AsyncStream { rawCont = $0 }
        self.rawFileContinuation = rawCont

        var progCont: AsyncStream<TetherDownloadProgress>.Continuation!
        self.progressUpdates = AsyncStream { progCont = $0 }
        self.progressContinuation = progCont
    }

    deinit {
        workerTask?.cancel()
        jpegContinuation.finish()
        styledCopyContinuation.finish()
        rawFileContinuation.finish()
        progressContinuation.finish()
    }

    public func updateStyledCopyConfig(
        autoSaveStyledCopy: Bool,
        style: ColorStyle,
        intensity: Float
    ) {
        self.autoSaveStyledCopy = autoSaveStyledCopy
        self.activeStyle = style
        self.activeStyleIntensity = min(max(intensity, 0.0), 1.0)
    }

    public func enqueue(_ item: TetherDownloadItem) async {
        await enqueue([item])
    }

    public func enqueue(_ items: [TetherDownloadItem]) async {
        guard !items.isEmpty else { return }

        if !isProcessing && lowPriorityQueue.isEmpty && activeRAWFilename == nil {
            completedRAWCount = 0
            totalRAWCount = 0
        }

        var didAddAny = false
        for item in items {
            if queuedOrCompletedObjectIDs.contains(item.objectID) {
                if item.requiresTransferComplete {
                    do {
                        try await executor.sendTransferComplete(objectID: item.objectID)
                    } catch {
                        await executor.sendCancelTransfer(objectID: item.objectID)
                    }
                }
                continue
            }

            queuedOrCompletedObjectIDs.insert(item.objectID)
            didAddAny = true

            switch item.priority {
            case .high:
                highPriorityQueue.append(item)
            case .low:
                lowPriorityQueue.append(item)
                totalRAWCount += 1
            }
        }

        guard didAddAny else { return }
        emitProgress()
        startWorkerIfNeeded()
    }

    public func waitUntilIdle() async {
        if !isProcessing && highPriorityQueue.isEmpty && lowPriorityQueue.isEmpty {
            return
        }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    public func cancelAll() async {
        workerTask?.cancel()
        workerTask = nil

        let pendingHigh = highPriorityQueue
        let pendingLow = lowPriorityQueue
        highPriorityQueue.removeAll()
        lowPriorityQueue.removeAll()

        for item in pendingHigh + pendingLow where item.requiresTransferComplete {
            await executor.sendCancelTransfer(objectID: item.objectID)
        }

        activeRAWFilename = nil
        activeRAWBytesReceived = 0
        activeRAWExpectedBytes = 0
        isProcessing = false
        emitProgress()
        resumeIdleWaiters()
    }

    public var currentProgress: TetherDownloadProgress {
        TetherDownloadProgress(
            completedRAWCount: completedRAWCount,
            totalRAWCount: totalRAWCount,
            activeRAWFilename: activeRAWFilename,
            activeRAWBytesReceived: activeRAWBytesReceived,
            activeRAWExpectedBytes: activeRAWExpectedBytes,
            pendingJPEGCount: highPriorityQueue.count,
            pendingRAWCount: lowPriorityQueue.count
        )
    }

    private func startWorkerIfNeeded() {
        guard !isProcessing else { return }
        isProcessing = true
        workerTask = Task { [weak self] in
            await self?.processLoop()
        }
    }

    private func processLoop() async {
        while !Task.isCancelled {
            guard let nextItem = dequeueNextItem() else {
                break
            }

            switch nextItem.kind {
            case .jpeg:
                await processJPEGItem(nextItem)
            case .raw:
                await processRAWItem(nextItem)
            }
        }

        activeRAWFilename = nil
        activeRAWBytesReceived = 0
        activeRAWExpectedBytes = 0
        isProcessing = false
        workerTask = nil
        emitProgress()
        resumeIdleWaiters()
    }

    private func dequeueNextItem() -> TetherDownloadItem? {
        if !highPriorityQueue.isEmpty {
            return highPriorityQueue.removeFirst()
        }
        if !lowPriorityQueue.isEmpty {
            return lowPriorityQueue.removeFirst()
        }
        return nil
    }

    private func processJPEGItem(_ item: TetherDownloadItem) async {
        let clock = ContinuousClock()
        let start = clock.now
        let resolvedName = resolvedFilename(for: item, fallbackExtension: "JPG")

        do {
            let jpegData = try await downloadInMemory(
                objectID: item.objectID,
                expectedSize: item.expectedSize
            )

            if item.requiresTransferComplete {
                try await executor.sendTransferComplete(objectID: item.objectID)
            }

            let elapsed = start.duration(to: clock.now)
            let durationMs = (Double(elapsed.components.seconds) * 1_000.0)
                + (Double(elapsed.components.attoseconds) / 1e15)

            let captured = CapturedJPEG(
                objectID: item.objectID,
                filename: resolvedName,
                data: jpegData,
                transferDurationMs: durationMs
            )

            await executor.logTransfer(
                String(format: "Downloaded %@ (%d bytes) in %.1f ms", captured.filename, jpegData.count, durationMs)
            )
            jpegContinuation.yield(captured)

            await saveStyledCopyIfNeeded(
                originalData: jpegData,
                originalFilename: captured.filename,
                objectID: item.objectID
            )
        } catch {
            await executor.logTransfer("Download failed for \(resolvedName): \(error.localizedDescription)")
            if item.requiresTransferComplete {
                await executor.sendCancelTransfer(objectID: item.objectID)
            }
        }

        emitProgress()
    }

    private func processRAWItem(_ item: TetherDownloadItem) async {
        let clock = ContinuousClock()
        let start = clock.now
        let resolvedName = resolvedFilename(for: item, fallbackExtension: "CR3")

        activeRAWFilename = resolvedName
        activeRAWBytesReceived = 0
        activeRAWExpectedBytes = item.expectedSize
        emitProgress()

        var tempFileURL: URL?

        do {
            try FileManager.default.createDirectory(
                at: rawStorageDirectory,
                withIntermediateDirectories: true
            )

            let partURL = rawStorageDirectory.appendingPathComponent(".\(UUID().uuidString).part")
            tempFileURL = partURL
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: partURL)

            var totalWritten: UInt64 = 0
            do {
                let targetSize = UInt32(min(item.expectedSize, UInt64(UInt32.max)))
                var offset: UInt32 = 0

                while targetSize == 0 || offset < targetSize {
                    try Task.checkCancellation()

                    let requestLength: UInt32
                    if targetSize > 0 {
                        requestLength = min(chunkSize, targetSize - offset)
                    } else {
                        requestLength = chunkSize
                    }

                    let chunk = try await executor.fetchPartialObjectChunk(
                        objectID: item.objectID,
                        offset: offset,
                        maxBytes: requestLength
                    )

                    if chunk.isEmpty {
                        if targetSize == 0 {
                            break
                        }
                        throw CanonPTPSessionError.emptyPartialObject(objectID: item.objectID, offset: offset)
                    }

                    try handle.write(contentsOf: chunk)
                    offset += UInt32(chunk.count)
                    totalWritten += UInt64(chunk.count)

                    activeRAWBytesReceived = totalWritten
                    emitProgress()

                    if targetSize == 0 && chunk.count < Int(requestLength) {
                        break
                    }
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }

            if item.requiresTransferComplete {
                try await executor.sendTransferComplete(objectID: item.objectID)
            }

            let destinationURL = uniqueDestinationURL(filename: resolvedName, objectID: item.objectID)
            try FileManager.default.moveItem(at: partURL, to: destinationURL)
            tempFileURL = nil

            let elapsed = start.duration(to: clock.now)
            let durationMs = (Double(elapsed.components.seconds) * 1_000.0)
                + (Double(elapsed.components.attoseconds) / 1e15)

            completedRAWCount += 1
            let saved = DownloadedRAWFile(
                objectID: item.objectID,
                filename: destinationURL.lastPathComponent,
                fileURL: destinationURL,
                byteCount: totalWritten,
                transferDurationMs: durationMs
            )

            await executor.logTransfer(
                String(
                    format: "Saved RAW %@ (%llu bytes) in %.1f ms",
                    saved.filename,
                    saved.byteCount,
                    durationMs
                )
            )
            rawFileContinuation.yield(saved)
        } catch {
            if let partURL = tempFileURL {
                try? FileManager.default.removeItem(at: partURL)
            }
            await executor.logTransfer("RAW download failed for \(resolvedName): \(error.localizedDescription)")
            if item.requiresTransferComplete {
                await executor.sendCancelTransfer(objectID: item.objectID)
            }
        }

        activeRAWFilename = nil
        activeRAWBytesReceived = 0
        activeRAWExpectedBytes = 0
        emitProgress()
    }

    private func downloadInMemory(objectID: UInt32, expectedSize: UInt64) async throws -> Data {
        let targetSize = UInt32(min(expectedSize, UInt64(UInt32.max)))
        var buffer = Data(capacity: Int(targetSize))
        var offset: UInt32 = 0

        while targetSize == 0 || offset < targetSize {
            try Task.checkCancellation()

            let requestLength: UInt32
            if targetSize > 0 {
                requestLength = min(chunkSize, targetSize - offset)
            } else {
                requestLength = chunkSize
            }

            let chunk = try await executor.fetchPartialObjectChunk(
                objectID: objectID,
                offset: offset,
                maxBytes: requestLength
            )

            if chunk.isEmpty {
                if targetSize == 0 {
                    break
                }
                throw CanonPTPSessionError.emptyPartialObject(objectID: objectID, offset: offset)
            }

            buffer.append(chunk)
            offset += UInt32(chunk.count)

            if targetSize == 0 && chunk.count < Int(requestLength) {
                break
            }
        }

        return buffer
    }

    private func resolvedFilename(for item: TetherDownloadItem, fallbackExtension: String) -> String {
        let sanitized = (item.filename as NSString).lastPathComponent
        if !sanitized.isEmpty && sanitized != "." && sanitized != ".." {
            return sanitized
        }
        return String(format: "IMG_%08X.%@", item.objectID, fallbackExtension)
    }

    private func uniqueDestinationURL(filename: String, objectID: UInt32) -> URL {
        let baseURL = rawStorageDirectory.appendingPathComponent(filename)
        if !FileManager.default.fileExists(atPath: baseURL.path) {
            return baseURL
        }

        let nsName = filename as NSString
        let stem = nsName.deletingPathExtension
        let ext = nsName.pathExtension
        let hexTagged = ext.isEmpty
            ? String(format: "%@_%08X", stem, objectID)
            : String(format: "%@_%08X.%@", stem, objectID, ext)
        let candidate = rawStorageDirectory.appendingPathComponent(hexTagged)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }

        let uniqueName = ext.isEmpty
            ? "\(stem)_\(UUID().uuidString.prefix(8))"
            : "\(stem)_\(UUID().uuidString.prefix(8)).\(ext)"
        return rawStorageDirectory.appendingPathComponent(uniqueName)
    }

    private func saveStyledCopyIfNeeded(
        originalData: Data,
        originalFilename: String,
        objectID: UInt32
    ) async {
        guard autoSaveStyledCopy, !activeStyle.isIdentity, activeStyleIntensity > 0.001 else {
            return
        }

        guard let encoded = styleEngine.renderCompressedImage(
            from: originalData,
            style: activeStyle,
            intensity: activeStyleIntensity,
            heifQuality: 0.85,
            jpegFallbackQuality: 0.88
        ) else {
            await executor.logTransfer("Styled render skipped for \(originalFilename)")
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: rawStorageDirectory,
                withIntermediateDirectories: true
            )

            let nsName = originalFilename as NSString
            let stem = nsName.deletingPathExtension
            let styledBaseName = "\(stem)_\(activeStyle.fileSuffix).\(encoded.fileExtension)"
            let destinationURL = uniqueDestinationURL(filename: styledBaseName, objectID: objectID)
            try encoded.data.write(to: destinationURL, options: .atomic)

            let record = SavedStyledJPEG(
                objectID: objectID,
                originalFilename: originalFilename,
                styledFilename: destinationURL.lastPathComponent,
                fileURL: destinationURL,
                styleName: activeStyle.name,
                isHEIF: encoded.isHEIF,
                byteCount: encoded.data.count
            )
            await executor.logTransfer("Saved styled copy \(record.styledFilename) (\(record.byteCount) bytes)")
            styledCopyContinuation.yield(record)
        } catch {
            await executor.logTransfer("Styled copy save failed for \(originalFilename): \(error.localizedDescription)")
        }
    }

    private func emitProgress() {
        progressContinuation.yield(currentProgress)
    }

    private func resumeIdleWaiters() {
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}
