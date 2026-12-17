import Foundation
import ImageCaptureCore
import os
import PTPCore

/// Errors surfaced by `USBPTPTransport`.
public enum USBPTPTransportError: Error, LocalizedError, Sendable {
    case notConnected
    case sessionNotOpen
    case sessionAlreadyOpening
    case disconnected(String?)
    case invalidPTPResponse(byteCount: Int)
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Không có máy ảnh USB nào được kết nối."
        case .sessionNotOpen:
            return "Phiên kết nối ImageCaptureCore chưa được mở."
        case .sessionAlreadyOpening:
            return "Đang trong quá trình mở phiên kết nối máy ảnh."
        case .disconnected(let reason):
            if let reason, !reason.isEmpty {
                return "Mất kết nối USB với máy ảnh: \(reason)"
            }
            return "Mất kết nối USB với máy ảnh (cáp bị rút hoặc phiên đã đóng)."
        case .invalidPTPResponse(let byteCount):
            return "Gói PTP Response không hợp lệ (\(byteCount) bytes)."
        case .transportError(let message):
            return "Lỗi truyền tải USB PTP: \(message)"
        }
    }
}

/// Lifecycle events emitted by `USBPTPTransport` for UI and session coordination.
public enum USBConnectionEvent: Sendable {
    case deviceDiscovered(name: String)
    case sessionOpened(name: String)
    case deviceDisconnected(name: String?, reason: String?)
    case log(String)
}

/// `ImageCaptureCore`-backed USB-C transport conforming to `PTPTransport`.
///
/// Bridges `ICCameraDevice.requestSendPTPCommand(_:outData:sendCommandDelegate:didSendCommandSelector:contextInfo:)`
/// to Swift `async/await` via `CheckedContinuation`, guarded by a lock-protected token table so sudden
/// cable disconnection (`didRemoveDevice` / `didCloseSessionWithError`) never leaks or double-resumes a continuation.
public final class USBPTPTransport: NSObject, PTPTransport, @unchecked Sendable {

    private struct State {
        var isBrowsing: Bool = false
        var activeCamera: ICCameraDevice?
        var activeCameraName: String?
        var isSessionOpen: Bool = false
        var openSessionContinuation: CheckedContinuation<Void, Error>?
        var nextTransactionID: UInt32 = 1
        var nextCommandToken: UInt = 1
        var pendingCommands: [UInt: CheckedContinuation<PTPResponse, Error>] = [:]
        var eventContinuation: AsyncStream<USBConnectionEvent>.Continuation?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private var deviceBrowser: ICDeviceBrowser?

    /// Stream of connection lifecycle events (device discovered, session opened, disconnected, debug logs).
    public let connectionEvents: AsyncStream<USBConnectionEvent>

    public override init() {
        let (stream, continuation) = AsyncStream.makeStream(of: USBConnectionEvent.self)
        self.connectionEvents = stream
        super.init()
        state.withLock { $0.eventContinuation = continuation }
    }

    deinit {
        failAllPendingContinuations(error: USBPTPTransportError.disconnected("Transport deallocated"))
        let cont = state.withLock { state -> AsyncStream<USBConnectionEvent>.Continuation? in
            let c = state.eventContinuation
            state.eventContinuation = nil
            return c
        }
        cont?.finish()
    }

    /// Name of the currently attached camera, if any.
    public var connectedCameraName: String? {
        state.withLock { $0.activeCameraName }
    }

    /// Whether an `ImageCaptureCore` session is currently open on the active camera.
    public var isSessionOpen: Bool {
        state.withLock { $0.isSessionOpen }
    }

    // MARK: - Discovery & Session Lifecycle

    /// Starts browsing for locally attached USB cameras via `ICDeviceBrowser`.
    public func startBrowsing() {
        let shouldStart = state.withLock { state -> Bool in
            guard !state.isBrowsing else { return false }
            state.isBrowsing = true
            return true
        }
        guard shouldStart else { return }

        dispatchToMain { [weak self] in
            guard let self else { return }
            let browser = ICDeviceBrowser()
            browser.delegate = self

            let rawMask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
            if let combinedMask = ICDeviceTypeMask(rawValue: rawMask) {
                browser.browsedDeviceTypeMask = combinedMask
            } else {
                browser.browsedDeviceTypeMask = .camera
            }

            self.deviceBrowser = browser
            browser.start()
            self.emitEvent(.log("ICDeviceBrowser started (local + camera)"))
        }
    }

    /// Stops browsing and closes any active camera session.
    public func stopBrowsing() {
        state.withLock { $0.isBrowsing = false }
        failAllPendingContinuations(error: USBPTPTransportError.disconnected("Stopped browsing"))

        dispatchToMain { [weak self] in
            guard let self else { return }
            let camera = self.state.withLock { state -> ICCameraDevice? in
                let cam = state.activeCamera
                state.activeCamera = nil
                state.activeCameraName = nil
                state.isSessionOpen = false
                return cam
            }
            camera?.requestCloseSession()
            camera?.delegate = nil
            self.deviceBrowser?.stop()
            self.deviceBrowser?.delegate = nil
            self.deviceBrowser = nil
            self.emitEvent(.log("ICDeviceBrowser stopped"))
        }
    }

    /// Opens an `ImageCaptureCore` session on the currently discovered `ICCameraDevice`.
    public func openSession() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let preparation: Result<ICCameraDevice?, USBPTPTransportError> = state.withLock { state in
                guard let camera = state.activeCamera else {
                    return .failure(.notConnected)
                }
                if state.isSessionOpen {
                    return .success(nil) // Already open
                }
                if state.openSessionContinuation != nil {
                    return .failure(.sessionAlreadyOpening)
                }
                state.openSessionContinuation = continuation
                return .success(camera)
            }

            switch preparation {
            case .failure(let error):
                continuation.resume(throwing: error)
            case .success(nil):
                continuation.resume(returning: ())
            case .success(let camera?):
                dispatchToMain { [weak self] in
                    guard let self else { return }
                    let stillWaiting = self.state.withLock { $0.openSessionContinuation != nil && $0.activeCamera === camera }
                    guard stillWaiting else { return }
                    camera.delegate = self
                    camera.requestOpenSession()
                    self.emitEvent(.log("requestOpenSession() sent to \(camera.name ?? "Camera")"))
                }
            }
        }
    }

    /// Closes the current `ImageCaptureCore` session and cancels any in-flight PTP commands.
    public func closeSession() {
        let camera = state.withLock { state -> ICCameraDevice? in
            let cam = state.activeCamera
            state.isSessionOpen = false
            return cam
        }
        failAllPendingContinuations(error: USBPTPTransportError.disconnected("Session closed"))

        guard let camera else { return }
        dispatchToMain {
            camera.requestCloseSession()
        }
    }

    // MARK: - PTPTransport

    public func sendCommand(opcode: UInt16, params: [UInt32], outData: Data?) async throws -> PTPResponse {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PTPResponse, Error>) in
            let registration: Result<(camera: ICCameraDevice, token: UInt, packet: Data), USBPTPTransportError> = state.withLock { state in
                guard let camera = state.activeCamera else {
                    return .failure(.notConnected)
                }
                guard state.isSessionOpen else {
                    return .failure(.sessionNotOpen)
                }

                let txID = state.nextTransactionID
                state.nextTransactionID = txID == UInt32.max ? 1 : txID + 1

                let token = state.nextCommandToken
                state.nextCommandToken = token == UInt.max ? 1 : token + 1

                let packet = buildPTPCommandPacket(opcode: opcode, params: params, transactionID: txID)
                state.pendingCommands[token] = continuation
                return .success((camera: camera, token: token, packet: packet))
            }

            switch registration {
            case .failure(let error):
                continuation.resume(throwing: error)

            case .success(let info):
                let token = info.token
                let packet = info.packet
                let camera = info.camera
                dispatchToMain { [weak self] in
                    guard let self else { return }
                    // Verify the command wasn't already cancelled by a disconnect before main queue ran.
                    let stillPending = self.state.withLock { state in
                        state.pendingCommands[token] != nil && state.activeCamera === camera && state.isSessionOpen
                    }
                    guard stillPending else { return }

                    let contextPtr = UnsafeMutableRawPointer(bitPattern: token)
                    camera.requestSendPTPCommand(
                        packet,
                        outData: outData,
                        sendCommandDelegate: self,
                        didSendCommand: #selector(self.didSendPTPCommand(_:inData:response:error:contextInfo:)),
                        contextInfo: contextPtr
                    )
                }
            }
        }
    }

    // MARK: - ImageCaptureCore PTP Callback

    @objc private func didSendPTPCommand(
        _ command: Data,
        inData data: Data?,
        response: Data?,
        error: Error?,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        guard let contextInfo else { return }
        let token = UInt(bitPattern: contextInfo)

        let continuation = state.withLock { state -> CheckedContinuation<PTPResponse, Error>? in
            state.pendingCommands.removeValue(forKey: token)
        }
        guard let continuation else {
            // Already failed/cancelled due to sudden disconnect; avoid double-resume.
            return
        }

        if let error {
            continuation.resume(throwing: USBPTPTransportError.transportError(error.localizedDescription))
            return
        }

        do {
            let parsed = try Self.parsePTPResponse(responseBlock: response, inData: data)
            continuation.resume(returning: parsed)
        } catch {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - PTP Response Block Parser

    /// Parses a PTP Response Block returned by `ImageCaptureCore`:
    /// `[length: UInt32][type=3: UInt16][responseCode: UInt16][transactionID: UInt32][params: UInt32...]`
    public static func parsePTPResponse(responseBlock: Data?, inData: Data?) throws -> PTPResponse {
        guard let responseBlock, responseBlock.count >= 8 else {
            throw USBPTPTransportError.invalidPTPResponse(byteCount: responseBlock?.count ?? 0)
        }

        let reader = PTPBinaryReader(data: responseBlock)
        let declaredLength = Int(try reader.readUInt32(at: 0))
        let responseCode = try reader.readUInt16(at: 6)

        let effectiveLength = min(max(declaredLength, 12), responseBlock.count)
        var params: [UInt32] = []

        if effectiveLength > 12 {
            var offset = 12
            while offset + 4 <= effectiveLength {
                let param = try reader.readUInt32(at: offset)
                params.append(param)
                offset += 4
            }
        }

        return PTPResponse(
            responseCode: responseCode,
            params: params,
            data: inData ?? Data()
        )
    }

    // MARK: - Safe Continuation Draining

    private func handleDisconnect(device: ICDevice?, error: Error?) {
        let disconnectedInfo = state.withLock { state -> (
            matchesActive: Bool,
            name: String?,
            openCont: CheckedContinuation<Void, Error>?,
            cmdConts: [CheckedContinuation<PTPResponse, Error>]
        ) in
            if let device, let active = state.activeCamera, active !== device {
                return (false, nil, nil, [])
            }

            let name = state.activeCameraName ?? device?.name
            state.activeCamera = nil
            state.activeCameraName = nil
            state.isSessionOpen = false

            let openCont = state.openSessionContinuation
            state.openSessionContinuation = nil

            let cmdConts = Array(state.pendingCommands.values)
            state.pendingCommands.removeAll()

            return (true, name, openCont, cmdConts)
        }

        guard disconnectedInfo.matchesActive else { return }

        let disconnectError = USBPTPTransportError.disconnected(error?.localizedDescription)
        disconnectedInfo.openCont?.resume(throwing: disconnectError)
        for cont in disconnectedInfo.cmdConts {
            cont.resume(throwing: disconnectError)
        }

        emitEvent(.deviceDisconnected(name: disconnectedInfo.name, reason: error?.localizedDescription))
    }

    private func failAllPendingContinuations(error: Error) {
        let drained = state.withLock { state -> (
            openCont: CheckedContinuation<Void, Error>?,
            cmdConts: [CheckedContinuation<PTPResponse, Error>]
        ) in
            let openCont = state.openSessionContinuation
            state.openSessionContinuation = nil

            let cmdConts = Array(state.pendingCommands.values)
            state.pendingCommands.removeAll()
            return (openCont, cmdConts)
        }

        drained.openCont?.resume(throwing: error)
        for cont in drained.cmdConts {
            cont.resume(throwing: error)
        }
    }

    private func emitEvent(_ event: USBConnectionEvent) {
        let cont = state.withLock { $0.eventContinuation }
        cont?.yield(event)
    }

    private func dispatchToMain(_ block: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}

// MARK: - ICDeviceBrowserDelegate

extension USBPTPTransport: ICDeviceBrowserDelegate {
    public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }

        let cameraName = camera.name ?? "Canon EOS"
        let accepted = state.withLock { state -> Bool in
            guard state.activeCamera == nil else { return false }
            state.activeCamera = camera
            state.activeCameraName = cameraName
            return true
        }

        guard accepted else { return }
        camera.delegate = self
        emitEvent(.deviceDiscovered(name: cameraName))
    }

    public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        handleDisconnect(device: device, error: nil)
    }
}

// MARK: - ICCameraDeviceDelegate

extension USBPTPTransport: ICCameraDeviceDelegate {
    public func didRemove(_ device: ICDevice) {
        handleDisconnect(device: device, error: nil)
    }

    public func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        let result = state.withLock { state -> (
            cont: CheckedContinuation<Void, Error>?,
            cameraName: String
        ) in
            let cont = state.openSessionContinuation
            state.openSessionContinuation = nil
            if error == nil {
                state.isSessionOpen = true
            } else {
                state.isSessionOpen = false
            }
            return (cont, state.activeCameraName ?? device.name ?? "Canon EOS")
        }

        if let error {
            result.cont?.resume(throwing: USBPTPTransportError.transportError(error.localizedDescription))
            emitEvent(.log("didOpenSessionWithError: \(error.localizedDescription)"))
        } else {
            result.cont?.resume(returning: ())
            emitEvent(.sessionOpened(name: result.cameraName))
        }
    }

    public func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        handleDisconnect(device: device, error: error)
    }

    public func deviceDidBecomeReady(_ device: ICDevice) {
        emitEvent(.log("deviceDidBecomeReady: \(device.name ?? "Camera")"))
    }

    public func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        emitEvent(.log("deviceDidBecomeReadyWithCompleteContentCatalog"))
    }

    public func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}

    public func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}

    public func cameraDevice(
        _ camera: ICCameraDevice,
        didReceiveThumbnail thumbnail: CGImage?,
        for item: ICCameraItem,
        error: Error?
    ) {}

    public func cameraDevice(
        _ camera: ICCameraDevice,
        didReceiveMetadata metadata: [AnyHashable: Any]?,
        for item: ICCameraItem,
        error: Error?
    ) {}

    public func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}

    public func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {
        emitEvent(.log("cameraDeviceDidChangeCapability"))
    }

    public func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        emitEvent(.log("didReceivePTPEvent (\(eventData.count) bytes)"))
    }

    public func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}

    public func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}
