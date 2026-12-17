import CoreImage
import Foundation
import MediaPipeline
import Observation
import Photos
import PTPCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum TetherConnectionState: Sendable, Equatable {
    case disconnected
    case connecting(cameraName: String)
    case connected(cameraName: String)

    public var title: String {
        switch self {
        case .disconnected:
            return "Chưa kết nối máy ảnh"
        case .connecting(let cameraName):
            return "Đang kết nối \(cameraName)..."
        case .connected(let cameraName):
            return cameraName
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

public enum TetherTab: Hashable, Sendable {
    case liveView
    case tether
    case card
}

@Observable
@MainActor
public final class TetherDebugViewModel {
    public private(set) var connectionState: TetherConnectionState = .disconnected
    public var captureDestination: CanonCaptureDestination = .both
    public private(set) var latestJPEG: CapturedJPEG?
    public private(set) var rawProgress: TetherDownloadProgress = .idle
    public private(set) var savedRAWFiles: [DownloadedRAWFile] = []
    public private(set) var logs: [PTPLogEntry] = []
    public private(set) var saveStatusMessage: String?
    public private(set) var isSavingPhoto: Bool = false

    public private(set) var cardItems: [CardMediaItem] = []
    public private(set) var cardThumbnails: [UInt32: Data] = [:]
    public private(set) var isLoadingCard: Bool = false
    public private(set) var cardStatusMessage: String?
    public private(set) var activeCardDownloadID: UInt32?
    public private(set) var cardDownloadFraction: Double = 0

    public private(set) var isLiveViewActive: Bool = false
    public private(set) var latestLiveViewFrame: LiveViewFrame?
    public private(set) var latestLiveViewJPEGData: Data?
    public private(set) var cameraProperties: CameraPropertyState = CameraPropertyState()
    public private(set) var tappedAFPoint: CGPoint?
    public private(set) var isTriggeringShutter: Bool = false

    public let styleEngine: StyleColorEngine
    public private(set) var availableStyles: [ColorStyle] = []
    public var selectedStyle: ColorStyle = .original
    public var styleIntensity: Float = 1.0
    public var keepRawOnCardOnly: Bool = true
    public var autoSaveStyledCopy: Bool = false
    public private(set) var savedStyledCopies: [SavedStyledJPEG] = []

    public private(set) var isRecordingLiveView: Bool = false
    public private(set) var recordingElapsedSeconds: Int = 0
    public private(set) var recordedVideoURL: URL?
    public private(set) var videoStatusMessage: String?
    public private(set) var isSavingVideo: Bool = false

    private let maxLogEntries = 500
    private let transport: USBPTPTransport
    private let videoRecorder: LiveViewVideoRecorder
    private var session: CanonPTPSession?
    private var cardBrowser: CardBrowserService?
    private var transportEventsTask: Task<Void, Never>?
    private var sessionImagesTask: Task<Void, Never>?
    private var sessionStyledCopiesTask: Task<Void, Never>?
    private var sessionRAWFilesTask: Task<Void, Never>?
    private var sessionProgressTask: Task<Void, Never>?
    private var sessionDestinationTask: Task<Void, Never>?
    private var sessionPropertyTask: Task<Void, Never>?
    private var sessionLiveViewTask: Task<Void, Never>?
    private var sessionLogsTask: Task<Void, Never>?
    private var recordingTimerTask: Task<Void, Never>?
    private var loadingThumbnailHandles: Set<UInt32> = []
    private var isStarted = false

    public init(
        transport: USBPTPTransport = USBPTPTransport(),
        styleEngine: StyleColorEngine = .shared
    ) {
        self.transport = transport
        self.styleEngine = styleEngine
        self.videoRecorder = LiveViewVideoRecorder(ciContext: styleEngine.ciContext)
        self.availableStyles = styleEngine.loadAvailableStyles(bundle: .main)
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        appendLog("Bắt đầu quét thiết bị USB-C...")
        transport.startBrowsing()

        transportEventsTask = Task { [weak self] in
            guard let self else { return }
            for await event in self.transport.connectionEvents {
                guard !Task.isCancelled else { break }
                await self.handleUSBEvent(event)
            }
        }
    }

    public func stop() {
        isStarted = false
        transportEventsTask?.cancel()
        transportEventsTask = nil
        teardownSession()
        transport.stopBrowsing()
        connectionState = .disconnected
    }

    public func setCaptureDestination(_ destination: CanonCaptureDestination) {
        captureDestination = destination
        guard let session, connectionState.isConnected else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await session.setCaptureDestination(destination)
            } catch {
                self.appendLog("Lỗi đổi CaptureDestination: \(error.localizedDescription)")
            }
        }
    }

    public func saveLatestJPEGToPhotos() {
        guard let jpeg = latestJPEG, !isSavingPhoto else { return }
        isSavingPhoto = true
        saveStatusMessage = nil

        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingPhoto = false }

            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                self.saveStatusMessage = "Chưa có quyền ghi vào thư viện Photos."
                self.appendLog("Photos: bị từ chối quyền addOnly")
                return
            }

            let encoded = self.styleEngine.renderCompressedImage(
                from: jpeg.data,
                style: .original,
                intensity: 1.0,
                heifQuality: 0.85,
                jpegFallbackQuality: 0.88
            )
            let exportData = encoded?.data ?? jpeg.data
            let exportFilename: String
            if let encoded {
                let stem = (jpeg.filename as NSString).deletingPathExtension
                exportFilename = "\(stem).\(encoded.fileExtension)"
            } else {
                exportFilename = jpeg.filename
            }

            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = exportFilename
                    request.addResource(with: .photo, data: exportData, options: options)
                }
                self.saveStatusMessage = "Đã lưu \(exportFilename) vào Photos."
                self.appendLog("Photos: đã lưu \(exportFilename) (\(exportData.count) bytes)")
            } catch {
                self.saveStatusMessage = "Lưu thất bại: \(error.localizedDescription)"
                self.appendLog("Photos error: \(error.localizedDescription)")
            }
        }
    }

    public func loadCardItems() {
        guard let cardBrowser, connectionState.isConnected, !isLoadingCard else { return }
        isLoadingCard = true
        cardStatusMessage = nil

        Task { [weak self] in
            guard let self else { return }
            defer { self.isLoadingCard = false }

            do {
                let items = try await cardBrowser.fetchMediaItems()
                self.cardItems = items
                self.cardStatusMessage = items.isEmpty
                    ? "Không có ảnh trên thẻ nhớ."
                    : "Đã tải danh sách \(items.count) ảnh trên thẻ."
                self.appendLog("Thẻ nhớ: tìm thấy \(items.count) ảnh")
            } catch {
                self.cardStatusMessage = "Lỗi đọc thẻ nhớ: \(error.localizedDescription)"
                self.appendLog("Thẻ nhớ lỗi: \(error.localizedDescription)")
            }
        }
    }

    public func loadThumbnailIfNeeded(for item: CardMediaItem) async {
        guard let cardBrowser,
              cardThumbnails[item.objectHandle] == nil,
              !loadingThumbnailHandles.contains(item.objectHandle) else {
            return
        }

        loadingThumbnailHandles.insert(item.objectHandle)
        defer { loadingThumbnailHandles.remove(item.objectHandle) }

        do {
            let data = try await cardBrowser.fetchThumbnail(for: item.objectHandle)
            if !data.isEmpty {
                cardThumbnails[item.objectHandle] = data
            }
        } catch {
            appendLog("Lỗi tải thumbnail \(item.filename): \(error.localizedDescription)")
        }
    }

    public func downloadCardItemToPhotos(_ item: CardMediaItem) {
        guard let cardBrowser, activeCardDownloadID == nil else { return }
        activeCardDownloadID = item.objectHandle
        cardDownloadFraction = 0
        cardStatusMessage = "Đang tải \(item.filename)..."

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeCardDownloadID = nil
                self.cardDownloadFraction = 0
            }

            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                self.cardStatusMessage = "Chưa có quyền ghi vào thư viện Photos."
                self.appendLog("Photos: bị từ chối quyền addOnly")
                return
            }

            let progressHandler: @Sendable (UInt64, UInt64) -> Void = { [weak self] received, total in
                guard total > 0 else { return }
                let fraction = min(1.0, Double(received) / Double(total))
                Task { @MainActor [weak self] in
                    self?.cardDownloadFraction = fraction
                }
            }

            do {
                if item.isRAW {
                    let savedURL = try await cardBrowser.downloadOriginalToFile(
                        for: item,
                        onProgress: progressHandler
                    )
                    try await PHPhotoLibrary.shared().performChanges {
                        let request = PHAssetCreationRequest.forAsset()
                        let options = PHAssetResourceCreationOptions()
                        options.originalFilename = item.filename
                        request.addResource(with: .photo, fileURL: savedURL, options: options)
                    }
                    self.cardStatusMessage = "Đã lưu \(item.filename) vào Documents & Photos."
                } else {
                    let data = try await cardBrowser.downloadOriginalData(
                        for: item,
                        onProgress: progressHandler
                    )
                    try await PHPhotoLibrary.shared().performChanges {
                        let request = PHAssetCreationRequest.forAsset()
                        let options = PHAssetResourceCreationOptions()
                        options.originalFilename = item.filename
                        request.addResource(with: .photo, data: data, options: options)
                    }
                    self.cardStatusMessage = "Đã lưu \(item.filename) vào Photos."
                }
                self.appendLog("Thẻ nhớ: đã tải và lưu \(item.filename) vào Photos")
            } catch {
                self.cardStatusMessage = "Tải \(item.filename) thất bại: \(error.localizedDescription)"
                self.appendLog("Thẻ nhớ lỗi tải \(item.filename): \(error.localizedDescription)")
            }
        }
    }

    public func clearLogs() {
        logs.removeAll()
    }

    public func toggleLiveView() {
        if isLiveViewActive {
            stopLiveView()
        } else {
            startLiveView()
        }
    }

    public func startLiveView(outputDevice: CanonEVFOutputDevice = .pc) {
        guard let session, connectionState.isConnected, !isLiveViewActive else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await session.startLiveView(outputDevice: outputDevice)
                self.isLiveViewActive = true
            } catch {
                self.appendLog("Lỗi bật Live View: \(error.localizedDescription)")
            }
        }
    }

    public func stopLiveView() {
        guard let session, isLiveViewActive else { return }
        if isRecordingLiveView {
            stopLiveViewRecording()
        }
        isLiveViewActive = false

        Task { [weak self] in
            guard let self else { return }
            do {
                try await session.stopLiveView()
            } catch {
                self.appendLog("Lỗi tắt Live View: \(error.localizedDescription)")
            }
        }
    }

    public func updateDeviceProperty(_ property: CanonPTPDeviceProperty, value: UInt32) {
        guard let session, connectionState.isConnected else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await session.setDeviceProperty(property, value: value)
            } catch {
                self.appendLog("Lỗi đổi thông số \(property): \(error.localizedDescription)")
            }
        }
    }

    public func setTouchAFPosition(normalizedX: Double, normalizedY: Double) {
        guard let session, connectionState.isConnected else { return }
        let clampedX = min(max(normalizedX, 0.0), 1.0)
        let clampedY = min(max(normalizedY, 0.0), 1.0)
        tappedAFPoint = CGPoint(x: clampedX, y: clampedY)

        let coordWidth = Double(latestLiveViewFrame?.coordinateSize?.width ?? 6000)
        let coordHeight = Double(latestLiveViewFrame?.coordinateSize?.height ?? 4000)
        let sensorX = UInt32((clampedX * coordWidth).rounded())
        let sensorY = UInt32((clampedY * coordHeight).rounded())

        Task { [weak self] in
            guard let self else { return }
            do {
                try await session.setTouchAFPosition(x: sensorX, y: sensorY)
            } catch {
                self.appendLog("Lỗi chạm lấy nét: \(error.localizedDescription)")
            }
        }
    }

    public func triggerAutoFocus() {
        guard let session, connectionState.isConnected else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await session.triggerAutoFocus()
            } catch {
                self.appendLog("Lỗi DoAf: \(error.localizedDescription)")
            }
        }
    }

    public func triggerRemoteShutter() {
        guard let session, connectionState.isConnected, !isTriggeringShutter else { return }
        isTriggeringShutter = true

        Task { [weak self] in
            guard let self else { return }
            defer { self.isTriggeringShutter = false }
            do {
                try await session.triggerRemoteShutter()
            } catch {
                self.appendLog("Lỗi chụp từ xa: \(error.localizedDescription)")
            }
        }
    }

    public func reloadColorStyles() {
        availableStyles = styleEngine.loadAvailableStyles(bundle: .main)
        if !availableStyles.contains(selectedStyle) {
            selectedStyle = .original
            syncStyledCopyConfiguration()
        }
    }

    public func selectColorStyle(_ style: ColorStyle) {
        selectedStyle = style
        syncStyledCopyConfiguration()
    }

    public func updateStyleIntensity(_ intensity: Float) {
        styleIntensity = min(max(intensity, 0.0), 1.0)
        syncStyledCopyConfiguration()
    }

    public func setAutoSaveStyledCopy(_ enabled: Bool) {
        autoSaveStyledCopy = enabled
        syncStyledCopyConfiguration()
    }

    public func setKeepRawOnCardOnly(_ enabled: Bool) {
        keepRawOnCardOnly = enabled
        guard let session else { return }
        Task {
            await session.setKeepRawOnCardOnly(enabled)
        }
    }

    public func toggleLiveViewRecording() {
        if isRecordingLiveView {
            stopLiveViewRecording()
        } else {
            startLiveViewRecording()
        }
    }

    public func startLiveViewRecording() {
        guard isLiveViewActive, !isRecordingLiveView else { return }
        recordedVideoURL = nil
        videoStatusMessage = nil

        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.videoRecorder.startRecording()
                self.isRecordingLiveView = true
                self.recordingElapsedSeconds = 0
                self.startRecordingTimer()
                self.appendLog("Bắt đầu quay video Live View")
            } catch {
                self.videoStatusMessage = "Lỗi quay video: \(error.localizedDescription)"
                self.appendLog("Lỗi bắt đầu quay video: \(error.localizedDescription)")
            }
        }
    }

    public func stopLiveViewRecording() {
        guard isRecordingLiveView else { return }
        isRecordingLiveView = false
        stopRecordingTimer()

        Task { [weak self] in
            guard let self else { return }
            do {
                let outputURL = try await self.videoRecorder.stopRecording()
                self.recordedVideoURL = outputURL
                self.videoStatusMessage = "Đã ghi video Live View xong."
                self.appendLog("Video Live View đã lưu: \(outputURL.lastPathComponent)")
            } catch {
                self.videoStatusMessage = "Dừng quay thất bại: \(error.localizedDescription)"
                self.appendLog("Lỗi dừng quay video: \(error.localizedDescription)")
            }
        }
    }

    public func saveRecordedVideoToPhotos() {
        guard let videoURL = recordedVideoURL, !isSavingVideo else { return }
        isSavingVideo = true
        videoStatusMessage = nil

        Task { [weak self] in
            guard let self else { return }
            defer { self.isSavingVideo = false }

            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                self.videoStatusMessage = "Chưa có quyền ghi vào thư viện Photos."
                return
            }

            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .video, fileURL: videoURL, options: nil)
                }
                self.videoStatusMessage = "Đã lưu video vào Photos."
                self.appendLog("Photos: đã lưu video \(videoURL.lastPathComponent)")
            } catch {
                self.videoStatusMessage = "Lưu video thất bại: \(error.localizedDescription)"
                self.appendLog("Photos video error: \(error.localizedDescription)")
            }
        }
    }

    private func syncStyledCopyConfiguration() {
        guard let session else { return }
        let autoSave = autoSaveStyledCopy
        let style = selectedStyle
        let intensity = styleIntensity
        Task {
            await session.configureStyledCopy(autoSave: autoSave, style: style, intensity: intensity)
        }
    }

    private func startRecordingTimer() {
        recordingTimerTask?.cancel()
        recordingTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.isRecordingLiveView else { break }
                self.recordingElapsedSeconds += 1
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimerTask?.cancel()
        recordingTimerTask = nil
    }

    private func handleUSBEvent(_ event: USBConnectionEvent) async {
        switch event {
        case .deviceDiscovered(let name):
            appendLog("Phát hiện máy ảnh: \(name)")
            connectionState = .connecting(cameraName: name)
            await establishSession(cameraName: name)

        case .sessionOpened(let name):
            appendLog("ImageCaptureCore session đã mở: \(name)")

        case .deviceDisconnected(let name, let reason):
            let reasonText = reason.map { " (\($0))" } ?? ""
            appendLog("Đã ngắt kết nối \(name ?? "máy ảnh")\(reasonText)")
            teardownSession()
            connectionState = .disconnected

        case .log(let message):
            appendLog(message)
        }
    }

    private func establishSession(cameraName: String) async {
        do {
            try await transport.openSession()

            let newSession = CanonPTPSession(
                transport: transport,
                keepRawOnCardOnly: keepRawOnCardOnly,
                styleEngine: styleEngine
            )
            self.session = newSession
            self.cardBrowser = CardBrowserService(session: newSession)
            bindSessionStreams(newSession)

            await newSession.configureStyledCopy(
                autoSave: autoSaveStyledCopy,
                style: selectedStyle,
                intensity: styleIntensity
            )
            try await newSession.connectAndHandshake(destination: captureDestination)
            await newSession.startEventLoop()
            connectionState = .connected(cameraName: cameraName)
        } catch {
            appendLog("Kết nối thất bại: \(error.localizedDescription)")
            teardownSession()
            connectionState = .disconnected
        }
    }

    private func bindSessionStreams(_ session: CanonPTPSession) {
        sessionImagesTask?.cancel()
        sessionStyledCopiesTask?.cancel()
        sessionRAWFilesTask?.cancel()
        sessionProgressTask?.cancel()
        sessionDestinationTask?.cancel()
        sessionPropertyTask?.cancel()
        sessionLiveViewTask?.cancel()
        sessionLogsTask?.cancel()

        sessionImagesTask = Task { [weak self] in
            for await jpeg in session.capturedImages {
                guard let self, !Task.isCancelled else { break }
                self.latestJPEG = jpeg
                self.saveStatusMessage = nil
            }
        }

        sessionStyledCopiesTask = Task { [weak self] in
            for await copy in session.savedStyledCopies {
                guard let self, !Task.isCancelled else { break }
                self.savedStyledCopies.append(copy)
            }
        }

        sessionRAWFilesTask = Task { [weak self] in
            for await rawFile in session.downloadedRAWFiles {
                guard let self, !Task.isCancelled else { break }
                self.savedRAWFiles.append(rawFile)
            }
        }

        sessionProgressTask = Task { [weak self] in
            for await progress in session.downloadProgress {
                guard let self, !Task.isCancelled else { break }
                self.rawProgress = progress
            }
        }

        sessionDestinationTask = Task { [weak self] in
            for await destination in session.captureDestinationUpdates {
                guard let self, !Task.isCancelled else { break }
                self.captureDestination = destination
            }
        }

        sessionPropertyTask = Task { [weak self] in
            for await state in session.propertyStateUpdates {
                guard let self, !Task.isCancelled else { break }
                self.cameraProperties = state
            }
        }

        sessionLiveViewTask = Task { [weak self] in
            for await frame in session.liveViewFrames {
                guard let self, !Task.isCancelled else { break }
                self.latestLiveViewFrame = frame
                self.latestLiveViewJPEGData = frame.jpegData

                if self.isRecordingLiveView, let ciImage = CIImage(data: frame.jpegData) {
                    let styled = self.styleEngine.applyStyle(
                        to: ciImage,
                        style: self.selectedStyle,
                        intensity: self.styleIntensity
                    )
                    _ = try? await self.videoRecorder.appendFrame(styled)
                }
            }
        }

        sessionLogsTask = Task { [weak self] in
            for await entry in session.logs {
                guard let self, !Task.isCancelled else { break }
                self.appendLogEntry(entry)
            }
        }
    }

    private func teardownSession() {
        sessionImagesTask?.cancel()
        sessionImagesTask = nil
        sessionStyledCopiesTask?.cancel()
        sessionStyledCopiesTask = nil
        sessionRAWFilesTask?.cancel()
        sessionRAWFilesTask = nil
        sessionProgressTask?.cancel()
        sessionProgressTask = nil
        sessionDestinationTask?.cancel()
        sessionDestinationTask = nil
        sessionPropertyTask?.cancel()
        sessionPropertyTask = nil
        sessionLiveViewTask?.cancel()
        sessionLiveViewTask = nil
        sessionLogsTask?.cancel()
        sessionLogsTask = nil

        cardBrowser = nil
        cardItems.removeAll()
        cardThumbnails.removeAll()
        loadingThumbnailHandles.removeAll()
        rawProgress = .idle
        activeCardDownloadID = nil
        cardDownloadFraction = 0
        isLoadingCard = false
        isLiveViewActive = false
        latestLiveViewFrame = nil
        latestLiveViewJPEGData = nil
        cameraProperties = CameraPropertyState()
        tappedAFPoint = nil
        isTriggeringShutter = false
        stopRecordingTimer()
        if isRecordingLiveView {
            isRecordingLiveView = false
            Task { [videoRecorder] in
                await videoRecorder.cancelRecording()
            }
        }

        if let activeSession = session {
            session = nil
            Task {
                await activeSession.stopLiveViewLoopOnly()
                await activeSession.stopEventLoop()
                await activeSession.cancelPendingDownloads()
            }
        }
    }

    private func appendLog(_ message: String) {
        appendLogEntry(PTPLogEntry(message: message))
    }

    private func appendLogEntry(_ entry: PTPLogEntry) {
        logs.append(entry)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }
}

@MainActor
public struct TetherDebugView: View {
    @State private var viewModel: TetherDebugViewModel
    @State private var selectedTab: TetherTab = .tether

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private let cardGridColumns = [
        GridItem(.adaptive(minimum: 112), spacing: 10)
    ]

    public init(viewModel: TetherDebugViewModel? = nil) {
        _viewModel = State(initialValue: viewModel ?? TetherDebugViewModel())
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            LiveViewScreen(viewModel: viewModel)
                .tabItem {
                    Label("Live View", systemImage: "viewfinder")
                }
                .tag(TetherTab.liveView)

            tetherTabView
                .tabItem {
                    Label("Tether", systemImage: "camera")
                }
                .tag(TetherTab.tether)

            cardBrowserTabView
                .tabItem {
                    Label("Thẻ nhớ", systemImage: "sdcard")
                }
                .tag(TetherTab.card)
        }
        .onAppear {
            viewModel.start()
        }
        .onDisappear {
            viewModel.stop()
        }
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .card && viewModel.connectionState.isConnected && viewModel.cardItems.isEmpty {
                viewModel.loadCardItems()
            }
        }
    }

    private var tetherTabView: some View {
        NavigationStack {
            VStack(spacing: 12) {
                connectionStatusBar
                destinationPicker
                storageStrategySection
                rawBackgroundProgressSection
                imagePreviewSection
                logSection
            }
            .padding()
            .navigationTitle("AndyCine")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    private var cardBrowserTabView: some View {
        NavigationStack {
            VStack(spacing: 12) {
                connectionStatusBar
                cardToolbar

                if let activeID = viewModel.activeCardDownloadID,
                   let activeItem = viewModel.cardItems.first(where: { $0.objectHandle == activeID }) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Đang tải \(activeItem.filename)...")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text("\(Int(viewModel.cardDownloadFraction * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: viewModel.cardDownloadFraction)
                    }
                    .padding(10)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                } else if let cardStatus = viewModel.cardStatusMessage {
                    Text(cardStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                cardGridContent
            }
            .padding()
            .navigationTitle("AndyCine Thẻ nhớ")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    private var connectionStatusBar: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)

            Text(viewModel.connectionState.title)
                .font(.headline)
                .lineLimit(1)

            Spacer()

            Text(statusBadgeText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private var destinationPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CaptureDestination (0xD11C)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            Picker("CaptureDestination", selection: Binding(
                get: { viewModel.captureDestination },
                set: { viewModel.setCaptureDestination($0) }
            )) {
                ForEach(CanonCaptureDestination.allCases) { destination in
                    Text(destination.displayName).tag(destination)
                }
            }
            .pickerStyle(.segmented)

            if viewModel.captureDestination.isCardlessMode {
                Text("Chế độ chụp không cần thẻ nhớ: ảnh truyền trực tiếp qua RAM.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var storageStrategySection: some View {
        VStack(spacing: 6) {
            Toggle(
                "Giữ RAW trên thẻ (chỉ lưu bản nhẹ)",
                isOn: Binding(
                    get: { viewModel.keepRawOnCardOnly },
                    set: { viewModel.setKeepRawOnCardOnly($0) }
                )
            )
            .font(.caption.weight(.medium))

            Toggle(
                "Tự lưu bản áp màu HEIF",
                isOn: Binding(
                    get: { viewModel.autoSaveStyledCopy },
                    set: { viewModel.setAutoSaveStyledCopy($0) }
                )
            )
            .font(.caption.weight(.medium))

            if !viewModel.savedStyledCopies.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.orange)
                        .font(.caption2)
                    Text("Đã tự lưu \(viewModel.savedStyledCopies.count) bản áp màu HEIF")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var rawBackgroundProgressSection: some View {
        let progress = viewModel.rawProgress
        if progress.isDownloadingRAW {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Đang tải CR3: \(progress.currentRAWIndex)/\(progress.totalRAWCount)")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    if let activeName = progress.activeRAWFilename {
                        Text(activeName)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                ProgressView(value: progress.overallFraction)

                if progress.activeRAWExpectedBytes > 0 {
                    Text(
                        String(
                            format: "%.1f / %.1f MB (nền)",
                            Double(progress.activeRAWBytesReceived) / 1_048_576.0,
                            Double(progress.activeRAWExpectedBytes) / 1_048_576.0
                        )
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        } else if !viewModel.savedRAWFiles.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                Text("Đã lưu \(viewModel.savedRAWFiles.count) file CR3 vào Documents")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var imagePreviewSection: some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black.opacity(0.9))

                if let jpeg = viewModel.latestJPEG, let renderedImage = makeSwiftUIImage(from: jpeg.data) {
                    renderedImage
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(4)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "camera.aperture")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("Bấm nút chụp trên máy ảnh để nhận JPEG")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 240)

            HStack {
                if let jpeg = viewModel.latestJPEG {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(jpeg.filename)
                            .font(.subheadline.monospaced().weight(.semibold))
                        Text(
                            String(
                                format: "%.2f MB • %.1f ms",
                                Double(jpeg.data.count) / 1_048_576.0,
                                jpeg.transferDurationMs
                            )
                        )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Chưa có ảnh JPEG")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    viewModel.saveLatestJPEGToPhotos()
                } label: {
                    if viewModel.isSavingPhoto {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Lưu vào Photos", systemImage: "square.and.arrow.down")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.latestJPEG == nil || viewModel.isSavingPhoto)
            }

            if let saveStatus = viewModel.saveStatusMessage {
                Text(saveStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var cardToolbar: some View {
        HStack {
            Text("Ảnh trên thẻ (\(viewModel.cardItems.count))")
                .font(.subheadline.weight(.semibold))

            Spacer()

            Button {
                viewModel.loadCardItems()
            } label: {
                if viewModel.isLoadingCard {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Làm mới", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .disabled(!viewModel.connectionState.isConnected || viewModel.isLoadingCard)
        }
    }

    @ViewBuilder
    private var cardGridContent: some View {
        if !viewModel.connectionState.isConnected {
            Spacer()
            VStack(spacing: 8) {
                Image(systemName: "sdcard")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Kết nối máy ảnh để duyệt ảnh trên thẻ nhớ")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        } else if viewModel.isLoadingCard && viewModel.cardItems.isEmpty {
            Spacer()
            ProgressView("Đang đọc danh sách ảnh trên thẻ...")
            Spacer()
        } else if viewModel.cardItems.isEmpty {
            Spacer()
            VStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Chưa có ảnh nào trên thẻ nhớ")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Đọc thẻ nhớ") {
                    viewModel.loadCardItems()
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: cardGridColumns, spacing: 10) {
                    ForEach(viewModel.cardItems) { item in
                        cardThumbnailCell(for: item)
                            .task(id: item.objectHandle) {
                                await viewModel.loadThumbnailIfNeeded(for: item)
                            }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func cardThumbnailCell(for item: CardMediaItem) -> some View {
        let isDownloading = viewModel.activeCardDownloadID == item.objectHandle

        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.85))
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .overlay {
                        if let thumbData = viewModel.cardThumbnails[item.objectHandle],
                           let thumbImage = makeSwiftUIImage(from: thumbData) {
                            thumbImage
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                Text(item.formatBadge)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(item.isRAW ? Color.orange.opacity(0.9) : Color.blue.opacity(0.85))
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .padding(4)
            }
            .onTapGesture {
                viewModel.downloadCardItemToPhotos(item)
            }

            Text(item.filename)
                .font(.caption2.monospaced().weight(.semibold))
                .lineLimit(1)

            HStack(spacing: 4) {
                Text(item.formattedSize)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    viewModel.downloadCardItemToPhotos(item)
                } label: {
                    if isDownloading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "square.and.arrow.down")
                            .font(.caption)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.activeCardDownloadID != nil)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("PTP Log (\(viewModel.logs.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Xóa log") {
                    viewModel.clearLogs()
                }
                .font(.caption)
                .disabled(viewModel.logs.isEmpty)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(viewModel.logs) { entry in
                            Text("\(Self.timeFormatter.string(from: entry.timestamp))  \(entry.message)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(entry.id)
                        }
                    }
                    .padding(8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                .onChange(of: viewModel.logs.last?.id) { _, lastID in
                    if let lastID {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var statusColor: Color {
        switch viewModel.connectionState {
        case .disconnected: return .red
        case .connecting: return .orange
        case .connected: return .green
        }
    }

    private var statusBadgeText: String {
        switch viewModel.connectionState {
        case .disconnected: return "OFFLINE"
        case .connecting: return "SYNCING"
        case .connected: return "USB-C READY"
        }
    }

    private func makeSwiftUIImage(from data: Data) -> Image? {
        #if canImport(UIKit)
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #elseif canImport(AppKit)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
    }
}
