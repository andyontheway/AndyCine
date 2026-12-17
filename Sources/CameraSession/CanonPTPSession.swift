import Foundation
import MediaPipeline
import os
import PTPCore

public enum CanonCaptureDestination: UInt32, CaseIterable, Sendable, Equatable, Identifiable {
    case card = 0x02
    case host = 0x04
    case both = 0x06

    public var id: UInt32 { rawValue }

    public var displayName: String {
        switch self {
        case .card: return "Card"
        case .host: return "Host (Không thẻ)"
        case .both: return "Both"
        }
    }

    public var isCardlessMode: Bool {
        self == .host
    }
}

public enum CanonEVFOutputDevice: UInt32, CaseIterable, Sendable, Equatable, Identifiable {
    case off = 0x00
    case camera = 0x01
    case pc = 0x02
    case both = 0x03

    public var id: UInt32 { rawValue }
}

public enum PTPCommandPriority: Int, Sendable, Equatable, Comparable {
    case normal = 0
    case low = 1

    public static func < (lhs: PTPCommandPriority, rhs: PTPCommandPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct CameraPropertyState: Sendable, Equatable {
    public var currentValues: [CanonPTPDeviceProperty: UInt32]
    public var availableValues: [CanonPTPDeviceProperty: [UInt32]]

    public init(
        currentValues: [CanonPTPDeviceProperty: UInt32] = [:],
        availableValues: [CanonPTPDeviceProperty: [UInt32]] = [:]
    ) {
        self.currentValues = currentValues
        self.availableValues = availableValues
    }

    public func currentValue(for property: CanonPTPDeviceProperty) -> UInt32? {
        currentValues[property]
    }

    public func availableOptions(for property: CanonPTPDeviceProperty) -> [UInt32] {
        availableValues[property] ?? []
    }
}

public struct CapturedJPEG: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let objectID: UInt32
    public let filename: String
    public let data: Data
    public let transferDurationMs: Double
    public let capturedAt: Date

    public init(
        id: UUID = UUID(),
        objectID: UInt32,
        filename: String,
        data: Data,
        transferDurationMs: Double,
        capturedAt: Date = Date()
    ) {
        self.id = id
        self.objectID = objectID
        self.filename = filename
        self.data = data
        self.transferDurationMs = transferDurationMs
        self.capturedAt = capturedAt
    }
}

public struct PTPLogEntry: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), message: String) {
        self.id = id
        self.timestamp = timestamp
        self.message = message
    }
}

public enum CanonPTPSessionError: Error, LocalizedError, Sendable, Equatable {
    case ptpError(opcode: UInt16, responseCode: UInt16)
    case deviceBusyExhausted(opcode: UInt16)
    case emptyPartialObject(objectID: UInt32, offset: UInt32)
    case sessionDeallocated

    public var errorDescription: String? {
        switch self {
        case .ptpError(let opcode, let responseCode):
            return String(format: "Lệnh PTP 0x%04X thất bại với mã phản hồi 0x%04X.", opcode, responseCode)
        case .deviceBusyExhausted(let opcode):
            return String(format: "Lệnh PTP 0x%04X liên tục gặp DeviceBusy (0x2019) sau 3 lần thử lại.", opcode)
        case .emptyPartialObject(let objectID, let offset):
            return String(format: "GetPartialObject trả về 0 byte cho object 0x%08X tại offset %u.", objectID, offset)
        case .sessionDeallocated:
            return "Phiên kết nối PTP đã bị giải phóng."
        }
    }
}

private final class WeakSessionTransferExecutor: TetherTransferExecutor, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<CanonPTPSession?>(initialState: nil)

    func attach(_ session: CanonPTPSession) {
        lock.withLock { $0 = session }
    }

    func fetchPartialObjectChunk(objectID: UInt32, offset: UInt32, maxBytes: UInt32) async throws -> Data {
        guard let session = lock.withLock({ $0 }) else {
            throw CanonPTPSessionError.sessionDeallocated
        }
        let response = try await session.sendPTPCommand(
            opcode: CanonPTPOpcode.getPartialObject.rawValue,
            params: [objectID, offset, maxBytes],
            outData: nil,
            verboseLog: false
        )
        return response.data
    }

    func sendTransferComplete(objectID: UInt32) async throws {
        guard let session = lock.withLock({ $0 }) else {
            throw CanonPTPSessionError.sessionDeallocated
        }
        _ = try await session.sendPTPCommand(
            opcode: CanonPTPOpcode.transferComplete.rawValue,
            params: [objectID],
            outData: nil
        )
    }

    func sendCancelTransfer(objectID: UInt32) async {
        guard let session = lock.withLock({ $0 }) else { return }
        await session.sendCancelTransferBestEffort(objectID: objectID)
    }

    func logTransfer(_ message: String) async {
        guard let session = lock.withLock({ $0 }) else { return }
        await session.appendSessionLog(message)
    }
}

public actor CanonPTPSession {
    public static let partialObjectChunkSize: UInt32 = 1_048_576
    public static let liveViewMaxBufferSize: UInt32 = 0x0020_0000
    // PTP_RC_CANON_EOS_ObjectNotReady (0xA102)
    public static let objectNotReadyResponseCode: UInt16 = 0xA102
    public static let jpegFormatCode: UInt32 = 0x3801
    public static let cr3FormatCode: UInt32 = 0xB108
    public static let defaultMaxBusyRetries: Int = 3
    public static let defaultBusyRetryDelayNanoseconds: UInt64 = 50_000_000
    public static let defaultEventPollIntervalNanoseconds: UInt64 = 150_000_000
    public static let defaultLiveViewIntervalNanoseconds: UInt64 = 33_000_000
    public static let defaultKeepAliveIntervalSeconds: TimeInterval = 20.0

    private let transport: any PTPTransport
    private let maxBusyRetries: Int
    private let busyRetryDelayNanoseconds: UInt64
    private let eventPollIntervalNanoseconds: UInt64
    private let liveViewIntervalNanoseconds: UInt64
    private let keepAliveIntervalSeconds: TimeInterval
    private let transferExecutor: WeakSessionTransferExecutor

    public let downloadQueue: TetherDownloadQueue
    public private(set) var currentCaptureDestination: CanonCaptureDestination = .both
    public private(set) var propertyState: CameraPropertyState = CameraPropertyState()
    public private(set) var isLiveViewActive: Bool = false
    public private(set) var keepRawOnCardOnly: Bool
    public private(set) var autoSaveStyledCopy: Bool = false
    public private(set) var activeColorStyle: ColorStyle = .original
    public private(set) var activeStyleIntensity: Float = 1.0

    private var isCommandInFlight: Bool = false
    private var normalCommandWaiters: [CheckedContinuation<Void, Never>] = []
    private var lowCommandWaiters: [CheckedContinuation<Void, Never>] = []
    private var eventLoopTask: Task<Void, Never>?
    private var liveViewLoopTask: Task<Void, Never>?

    private let destinationContinuation: AsyncStream<CanonCaptureDestination>.Continuation
    private let propertyStateContinuation: AsyncStream<CameraPropertyState>.Continuation
    private let liveViewFrameContinuation: AsyncStream<LiveViewFrame>.Continuation
    private let liveViewImageDataContinuation: AsyncStream<Data>.Continuation
    private let logContinuation: AsyncStream<PTPLogEntry>.Continuation

    public nonisolated let capturedImages: AsyncStream<CapturedJPEG>
    public nonisolated let savedStyledCopies: AsyncStream<SavedStyledJPEG>
    public nonisolated let downloadedRAWFiles: AsyncStream<DownloadedRAWFile>
    public nonisolated let downloadProgress: AsyncStream<TetherDownloadProgress>
    public nonisolated let captureDestinationUpdates: AsyncStream<CanonCaptureDestination>
    public nonisolated let propertyStateUpdates: AsyncStream<CameraPropertyState>
    public nonisolated let liveViewFrames: AsyncStream<LiveViewFrame>
    public nonisolated let liveViewImageData: AsyncStream<Data>
    public nonisolated let logs: AsyncStream<PTPLogEntry>

    public init(
        transport: any PTPTransport,
        maxBusyRetries: Int = CanonPTPSession.defaultMaxBusyRetries,
        busyRetryDelayNanoseconds: UInt64 = CanonPTPSession.defaultBusyRetryDelayNanoseconds,
        eventPollIntervalNanoseconds: UInt64 = CanonPTPSession.defaultEventPollIntervalNanoseconds,
        liveViewIntervalNanoseconds: UInt64 = CanonPTPSession.defaultLiveViewIntervalNanoseconds,
        keepAliveIntervalSeconds: TimeInterval = CanonPTPSession.defaultKeepAliveIntervalSeconds,
        keepRawOnCardOnly: Bool = true,
        rawStorageDirectory: URL? = nil,
        styleEngine: StyleColorEngine = .shared
    ) {
        self.transport = transport
        self.maxBusyRetries = maxBusyRetries
        self.busyRetryDelayNanoseconds = busyRetryDelayNanoseconds
        self.eventPollIntervalNanoseconds = eventPollIntervalNanoseconds
        self.liveViewIntervalNanoseconds = liveViewIntervalNanoseconds
        self.keepAliveIntervalSeconds = keepAliveIntervalSeconds
        self.keepRawOnCardOnly = keepRawOnCardOnly

        let executor = WeakSessionTransferExecutor()
        self.transferExecutor = executor

        let queue = TetherDownloadQueue(
            executor: executor,
            rawStorageDirectory: rawStorageDirectory,
            chunkSize: Self.partialObjectChunkSize,
            styleEngine: styleEngine
        )
        self.downloadQueue = queue
        self.capturedImages = queue.capturedImages
        self.savedStyledCopies = queue.savedStyledCopies
        self.downloadedRAWFiles = queue.downloadedRAWFiles
        self.downloadProgress = queue.progressUpdates

        var destCont: AsyncStream<CanonCaptureDestination>.Continuation!
        self.captureDestinationUpdates = AsyncStream { destCont = $0 }
        self.destinationContinuation = destCont

        var propCont: AsyncStream<CameraPropertyState>.Continuation!
        self.propertyStateUpdates = AsyncStream { propCont = $0 }
        self.propertyStateContinuation = propCont

        var lvFrameCont: AsyncStream<LiveViewFrame>.Continuation!
        self.liveViewFrames = AsyncStream { lvFrameCont = $0 }
        self.liveViewFrameContinuation = lvFrameCont

        var lvDataCont: AsyncStream<Data>.Continuation!
        self.liveViewImageData = AsyncStream { lvDataCont = $0 }
        self.liveViewImageDataContinuation = lvDataCont

        var logCont: AsyncStream<PTPLogEntry>.Continuation!
        self.logs = AsyncStream { logCont = $0 }
        self.logContinuation = logCont

        executor.attach(self)
    }

    deinit {
        eventLoopTask?.cancel()
        liveViewLoopTask?.cancel()
        destinationContinuation.finish()
        propertyStateContinuation.finish()
        liveViewFrameContinuation.finish()
        liveViewImageDataContinuation.finish()
        logContinuation.finish()
    }

    public func connectAndHandshake(destination: CanonCaptureDestination = .both) async throws {
        log("Handshake: starting (CaptureDestination=\(destination.displayName) [0x\(String(format: "%02X", destination.rawValue))])")

        _ = try await sendPTPCommand(
            opcode: CanonPTPOpcode.setRemoteMode.rawValue,
            params: [1],
            outData: nil
        )

        _ = try await sendPTPCommand(
            opcode: CanonPTPOpcode.setEventMode.rawValue,
            params: [1],
            outData: nil
        )

        try await setCaptureDestination(destination)
        log("Handshake: completed")
    }

    public func setCaptureDestination(_ destination: CanonCaptureDestination) async throws {
        try await setDeviceProperty(.captureDestination, value: destination.rawValue)
    }

    public func setKeepRawOnCardOnly(_ enabled: Bool) {
        keepRawOnCardOnly = enabled
        log("KeepRawOnCardOnly -> \(enabled ? "ON (giữ CR3 trên thẻ)" : "OFF (tải ngầm CR3)")")
    }

    public func configureStyledCopy(
        autoSave: Bool,
        style: ColorStyle,
        intensity: Float
    ) async {
        autoSaveStyledCopy = autoSave
        activeColorStyle = style
        activeStyleIntensity = min(max(intensity, 0.0), 1.0)
        await downloadQueue.updateStyledCopyConfig(
            autoSaveStyledCopy: autoSave,
            style: style,
            intensity: activeStyleIntensity
        )
    }

    public func setDeviceProperty(_ property: CanonPTPDeviceProperty, value: UInt32) async throws {
        let payload = buildSetPropExPayload(propCode: property.rawValue, value: value)
        _ = try await sendPTPCommand(
            opcode: CanonPTPOpcode.setDevicePropValueEx.rawValue,
            params: [],
            outData: payload,
            priority: .normal
        )

        propertyState.currentValues[property] = value
        propertyStateContinuation.yield(propertyState)

        if property == .captureDestination, let destination = CanonCaptureDestination(rawValue: value) {
            currentCaptureDestination = destination
            destinationContinuation.yield(destination)
        }

        let formatted = CanonValueTables.formatPropertyValue(property: property, rawValue: value)
        log(String(format: "Property 0x%04X -> %@ (0x%X)", property.rawValue, formatted, value))
    }

    public func startLiveView(outputDevice: CanonEVFOutputDevice = .pc) async throws {
        // EVFMode (0xD1B1) = 1, EVFOutputDevice (0xD1B0) = PC / Both
        try await setDeviceProperty(.evfMode, value: 1)
        try await setDeviceProperty(.evfOutputDevice, value: outputDevice.rawValue)

        isLiveViewActive = true
        guard liveViewLoopTask == nil else { return }

        log("Live View started (EVFOutputDevice=0x\(String(format: "%02X", outputDevice.rawValue)))")
        liveViewLoopTask = Task { [weak self] in
            await self?.runLiveViewLoop()
        }
    }

    public func stopLiveView() async throws {
        stopLiveViewLoopOnly()
        try await setDeviceProperty(.evfOutputDevice, value: CanonEVFOutputDevice.off.rawValue)
        try await setDeviceProperty(.evfMode, value: 0)
        log("Live View stopped")
    }

    public func stopLiveViewLoopOnly() {
        isLiveViewActive = false
        liveViewLoopTask?.cancel()
        liveViewLoopTask = nil
    }

    public func fetchLiveViewFrame() async throws -> LiveViewFrame? {
        do {
            let response = try await sendPTPCommand(
                opcode: CanonPTPOpcode.getViewFinderData.rawValue,
                params: [Self.liveViewMaxBufferSize],
                outData: nil,
                verboseLog: false,
                priority: .low
            )

            guard !response.data.isEmpty else { return nil }
            let frame = try LiveViewParser.parseFrame(response.data)
            liveViewFrameContinuation.yield(frame)
            liveViewImageDataContinuation.yield(frame.jpegData)
            return frame
        } catch CanonPTPSessionError.ptpError(_, Self.objectNotReadyResponseCode) {
            return nil
        } catch LiveViewParserError.missingJPEGData {
            return nil
        }
    }

    public func setTouchAFPosition(x: UInt32, y: UInt32, type: UInt32 = 3) async throws {
        // SetTouchAfPosition (0x915B): params = [type, x, y]
        _ = try await sendPTPCommand(
            opcode: CanonPTPOpcode.setTouchAfPosition.rawValue,
            params: [type, x, y],
            outData: nil,
            priority: .normal
        )
        log("TouchAF -> (\(x), \(y))")
    }

    public func triggerAutoFocus() async throws {
        // DoAf (0x9154)
        _ = try await sendPTPCommand(
            opcode: CanonPTPOpcode.doAf.rawValue,
            params: [],
            outData: nil,
            priority: .normal
        )
        log("DoAf triggered")
    }

    public func triggerRemoteShutter(pressDelayNanoseconds: UInt64 = 50_000_000) async throws {
        // RemoteReleaseOn (0x9128) [1->2], RemoteReleaseOff (0x9129) [2->1]
        _ = try await sendPTPCommand(
            opcode: CanonPTPOpcode.remoteReleaseOn.rawValue,
            params: [1, 0],
            outData: nil,
            priority: .normal
        )

        var didFullPress = false
        do {
            _ = try await sendPTPCommand(
                opcode: CanonPTPOpcode.remoteReleaseOn.rawValue,
                params: [2, 0],
                outData: nil,
                priority: .normal
            )
            didFullPress = true

            if pressDelayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: pressDelayNanoseconds)
            }

            _ = try await sendPTPCommand(
                opcode: CanonPTPOpcode.remoteReleaseOff.rawValue,
                params: [2],
                outData: nil,
                priority: .normal
            )
            _ = try await sendPTPCommand(
                opcode: CanonPTPOpcode.remoteReleaseOff.rawValue,
                params: [1],
                outData: nil,
                priority: .normal
            )
        } catch {
            if didFullPress {
                _ = try? await sendPTPCommand(
                    opcode: CanonPTPOpcode.remoteReleaseOff.rawValue,
                    params: [2],
                    outData: nil,
                    priority: .normal
                )
            }
            _ = try? await sendPTPCommand(
                opcode: CanonPTPOpcode.remoteReleaseOff.rawValue,
                params: [1],
                outData: nil,
                priority: .normal
            )
            throw error
        }
    }

    public func startEventLoop() {
        guard eventLoopTask == nil else { return }

        log("Event loop started (poll=\(eventPollIntervalNanoseconds / 1_000_000)ms, keepAlive=\(Int(keepAliveIntervalSeconds))s)")

        eventLoopTask = Task { [weak self] in
            await self?.runEventLoop()
        }
    }

    public func stopEventLoop() {
        guard let task = eventLoopTask else { return }
        task.cancel()
        eventLoopTask = nil
        log("Event loop stopped")
    }

    public func waitForDownloadsToFinish() async {
        await downloadQueue.waitUntilIdle()
    }

    public func cancelPendingDownloads() async {
        await downloadQueue.cancelAll()
    }

    public func pollEventsOnce(waitForDownloads: Bool = true) async throws {
        let response = try await sendPTPCommand(
            opcode: CanonPTPOpcode.getEvent.rawValue,
            params: [],
            outData: nil,
            verboseLog: false,
            priority: .normal
        )

        guard !response.data.isEmpty else { return }
        let events = CanonEventParser.parse(response.data)

        var itemsToEnqueue: [TetherDownloadItem] = []

        for event in events {
            if let item = await processEvent(event) {
                itemsToEnqueue.append(item)
            }
        }

        if !itemsToEnqueue.isEmpty {
            await downloadQueue.enqueue(itemsToEnqueue)
            if waitForDownloads {
                await downloadQueue.waitUntilIdle()
            }
        }
    }

    public func sendPTPCommand(
        opcode: UInt16,
        params: [UInt32] = [],
        outData: Data? = nil,
        verboseLog: Bool = true,
        priority: PTPCommandPriority = .normal
    ) async throws -> PTPResponse {
        await acquireCommandSlot(priority: priority)
        defer { releaseCommandSlot() }

        let paramsSummary = params.map { String(format: "0x%X", $0) }.joined(separator: ", ")

        for attempt in 0...maxBusyRetries {
            if verboseLog {
                let dataInfo = outData.map { ", out=\($0.count)B" } ?? ""
                let retrySuffix = attempt > 0 ? " [retry \(attempt)/\(maxBusyRetries)]" : ""
                log(String(format: "TX 0x%04X [%@]%@%@", opcode, paramsSummary, dataInfo, retrySuffix))
            }

            let response = try await transport.sendCommand(opcode: opcode, params: params, outData: outData)

            if response.responseCode == PTPResponseCode.ok.rawValue {
                if verboseLog {
                    log(String(format: "RX 0x%04X -> OK (0x2001, in=%dB)", opcode, response.data.count))
                }
                return response
            }

            if response.responseCode == PTPResponseCode.deviceBusy.rawValue {
                log(String(format: "RX 0x%04X -> DeviceBusy (0x2019), attempt %d/%d", opcode, attempt + 1, maxBusyRetries + 1))
                if attempt < maxBusyRetries {
                    try await Task.sleep(nanoseconds: busyRetryDelayNanoseconds)
                    continue
                }
                throw CanonPTPSessionError.deviceBusyExhausted(opcode: opcode)
            }

            if verboseLog {
                log(String(format: "RX 0x%04X -> ERROR 0x%04X", opcode, response.responseCode))
            }
            throw CanonPTPSessionError.ptpError(opcode: opcode, responseCode: response.responseCode)
        }

        throw CanonPTPSessionError.deviceBusyExhausted(opcode: opcode)
    }

    public func downloadPartialObject(
        objectID: UInt32,
        expectedSize: UInt64,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> Data {
        let chunkSize = Self.partialObjectChunkSize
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

            let response = try await sendPTPCommand(
                opcode: CanonPTPOpcode.getPartialObject.rawValue,
                params: [objectID, offset, requestLength],
                outData: nil,
                verboseLog: false
            )

            let receivedCount = response.data.count
            if receivedCount == 0 {
                if targetSize == 0 {
                    break
                }
                throw CanonPTPSessionError.emptyPartialObject(objectID: objectID, offset: offset)
            }

            buffer.append(response.data)
            offset += UInt32(receivedCount)
            onProgress?(UInt64(offset), expectedSize)

            if targetSize == 0 && receivedCount < Int(requestLength) {
                break
            }
        }

        return buffer
    }

    public func downloadPartialObjectToFile(
        objectID: UInt32,
        expectedSize: UInt64,
        destinationURL: URL,
        onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> UInt64 {
        let chunkSize = Self.partialObjectChunkSize
        let targetSize = UInt32(min(expectedSize, UInt64(UInt32.max)))
        var offset: UInt32 = 0
        var totalWritten: UInt64 = 0

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)

        do {
            while targetSize == 0 || offset < targetSize {
                try Task.checkCancellation()

                let requestLength: UInt32
                if targetSize > 0 {
                    requestLength = min(chunkSize, targetSize - offset)
                } else {
                    requestLength = chunkSize
                }

                let response = try await sendPTPCommand(
                    opcode: CanonPTPOpcode.getPartialObject.rawValue,
                    params: [objectID, offset, requestLength],
                    outData: nil,
                    verboseLog: false
                )

                let receivedCount = response.data.count
                if receivedCount == 0 {
                    if targetSize == 0 {
                        break
                    }
                    throw CanonPTPSessionError.emptyPartialObject(objectID: objectID, offset: offset)
                }

                try handle.write(contentsOf: response.data)
                offset += UInt32(receivedCount)
                totalWritten += UInt64(receivedCount)
                onProgress?(totalWritten, expectedSize)

                if targetSize == 0 && receivedCount < Int(requestLength) {
                    break
                }
            }
            try handle.close()
            return totalWritten
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }

    private func runEventLoop() async {
        let clock = ContinuousClock()
        var lastKeepAlive = clock.now

        while !Task.isCancelled {
            do {
                try await pollEventsOnce(waitForDownloads: false)

                let elapsed = lastKeepAlive.duration(to: clock.now)
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if elapsedSeconds >= keepAliveIntervalSeconds {
                    _ = try await sendPTPCommand(
                        opcode: CanonPTPOpcode.keepDeviceOn.rawValue,
                        params: [],
                        outData: nil
                    )
                    lastKeepAlive = clock.now
                }

                try await Task.sleep(nanoseconds: eventPollIntervalNanoseconds)
            } catch is CancellationError {
                break
            } catch let transportError as USBPTPTransportError {
                log("Event loop stopped: \(transportError.localizedDescription)")
                break
            } catch {
                log("Event loop error: \(error.localizedDescription)")
                do {
                    try await Task.sleep(nanoseconds: eventPollIntervalNanoseconds)
                } catch {
                    break
                }
            }
        }

        eventLoopTask = nil
    }

    private func runLiveViewLoop() async {
        while !Task.isCancelled && isLiveViewActive {
            do {
                _ = try await fetchLiveViewFrame()
                try await Task.sleep(nanoseconds: liveViewIntervalNanoseconds)
            } catch is CancellationError {
                break
            } catch let transportError as USBPTPTransportError {
                log("Live View stopped: \(transportError.localizedDescription)")
                break
            } catch {
                do {
                    try await Task.sleep(nanoseconds: max(liveViewIntervalNanoseconds, 50_000_000))
                } catch {
                    break
                }
            }
        }

        liveViewLoopTask = nil
        isLiveViewActive = false
    }

    private func processEvent(_ event: CanonPTPEvent) async -> TetherDownloadItem? {
        switch event {
        case .requestObjectTransfer(let objectID, let formatCode, let size, let filename):
            log(String(format: "EVT 0xC186 RequestObjectTransfer id=0x%08X fmt=0x%04X size=%u name=%@", objectID, formatCode, size, filename))

            if Self.isJPEG(filename: filename, formatCode: formatCode) {
                return TetherDownloadItem(
                    objectID: objectID,
                    formatCode: formatCode,
                    expectedSize: UInt64(size),
                    filename: filename,
                    kind: .jpeg,
                    requiresTransferComplete: true
                )
            }

            if Self.isCR3(filename: filename, formatCode: formatCode) {
                if keepRawOnCardOnly {
                    log("Keep RAW on card (0xC186): \(filename) — releasing camera RAM")
                    await sendCancelTransferBestEffort(objectID: objectID)
                    return nil
                }
                return TetherDownloadItem(
                    objectID: objectID,
                    formatCode: formatCode,
                    expectedSize: UInt64(size),
                    filename: filename,
                    kind: .raw,
                    requiresTransferComplete: true
                )
            }

            log("Skip unsupported object (0xC186): \(filename) — cancelling RAM transfer")
            await sendCancelTransferBestEffort(objectID: objectID)
            return nil

        case .objectAdded(let objectID, let formatCode, let size, let filename):
            log(String(format: "EVT ObjectAdded id=0x%08X fmt=0x%04X size=%llu name=%@", objectID, formatCode, size, filename))

            if Self.isJPEG(filename: filename, formatCode: formatCode) {
                return TetherDownloadItem(
                    objectID: objectID,
                    formatCode: formatCode,
                    expectedSize: size,
                    filename: filename,
                    kind: .jpeg,
                    requiresTransferComplete: false
                )
            }

            if Self.isCR3(filename: filename, formatCode: formatCode) {
                if keepRawOnCardOnly {
                    log("Keep RAW on card (ObjectAdded): \(filename)")
                    return nil
                }
                return TetherDownloadItem(
                    objectID: objectID,
                    formatCode: formatCode,
                    expectedSize: size,
                    filename: filename,
                    kind: .raw,
                    requiresTransferComplete: false
                )
            }

            log("Skip unsupported object (ObjectAdded): \(filename)")
            return nil

        case .propValueChanged(let propCode, let value):
            log(String(format: "EVT 0xC189 PropValueChanged prop=0x%04X val=0x%X", propCode, value))
            if let property = CanonPTPDeviceProperty(rawValue: propCode) {
                propertyState.currentValues[property] = value
                propertyStateContinuation.yield(propertyState)

                if property == .captureDestination, let updated = CanonCaptureDestination(rawValue: value) {
                    currentCaptureDestination = updated
                    destinationContinuation.yield(updated)
                }
            }
            return nil

        case .availListChanged(let propCode, let values):
            log(String(format: "EVT 0xC18A AvailListChanged prop=0x%04X count=%d", propCode, values.count))
            if let property = CanonPTPDeviceProperty(rawValue: propCode) {
                propertyState.availableValues[property] = values
                propertyStateContinuation.yield(propertyState)
            }
            return nil

        case .unknown(let code, let rawLength):
            log(String(format: "EVT Unknown code=0x%04X len=%d", code, rawLength))
            return nil
        }
    }

    fileprivate func sendCancelTransferBestEffort(objectID: UInt32) async {
        do {
            _ = try await sendPTPCommand(
                opcode: CanonPTPOpcode.cancelTransfer.rawValue,
                params: [objectID],
                outData: nil
            )
        } catch {
            log(String(format: "CancelTransfer (0x9118) failed for 0x%08X: %@", objectID, error.localizedDescription))
        }
    }

    fileprivate func appendSessionLog(_ message: String) {
        log(message)
    }

    public static func isJPEG(filename: String, formatCode: UInt32) -> Bool {
        let lower = filename.lowercased()
        if lower.hasSuffix(".cr3") || lower.hasSuffix(".cr2") || lower.hasSuffix(".crw") {
            return false
        }
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") {
            return true
        }
        return formatCode == jpegFormatCode
    }

    public static func isCR3(filename: String, formatCode: UInt32) -> Bool {
        let lower = filename.lowercased()
        if lower.hasSuffix(".cr3") {
            return true
        }
        return formatCode == cr3FormatCode
    }

    private func acquireCommandSlot(priority: PTPCommandPriority) async {
        if !isCommandInFlight {
            isCommandInFlight = true
            return
        }
        await withCheckedContinuation { continuation in
            switch priority {
            case .normal:
                normalCommandWaiters.append(continuation)
            case .low:
                lowCommandWaiters.append(continuation)
            }
        }
    }

    private func releaseCommandSlot() {
        if !normalCommandWaiters.isEmpty {
            let next = normalCommandWaiters.removeFirst()
            next.resume()
        } else if !lowCommandWaiters.isEmpty {
            let next = lowCommandWaiters.removeFirst()
            next.resume()
        } else {
            isCommandInFlight = false
        }
    }

    private func log(_ message: String) {
        logContinuation.yield(PTPLogEntry(message: message))
    }
}
