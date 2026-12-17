import CoreImage
import Foundation
import MediaPipeline
import MetalKit
import PTPCore
import SwiftUI

public enum CompositionGridOverlay: String, CaseIterable, Sendable, Identifiable {
    case none = "Tắt"
    case ruleOfThirds = "1/3"
    case goldenRatio = "Tỉ lệ vàng"
    case fibonacciSpiral = "Xoắn ốc"

    public var id: String { rawValue }
}

public enum AspectRatioMask: String, CaseIterable, Sendable, Identifiable {
    case none = "Gốc"
    case square1x1 = "1:1"
    case portrait4x5 = "4:5"
    case wide16x9 = "16:9"

    public var id: String { rawValue }

    public var ratio: CGFloat? {
        switch self {
        case .none: return nil
        case .square1x1: return 1.0
        case .portrait4x5: return 4.0 / 5.0
        case .wide16x9: return 16.0 / 9.0
        }
    }
}

final class LiveViewMetalRenderer: NSObject, MTKViewDelegate {
    private let styleEngine: StyleColorEngine
    private let commandQueue: MTLCommandQueue?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private var lastJPEGData: Data?
    private var currentImage: CIImage?
    private var activeStyle: ColorStyle = .original
    private var activeIntensity: Float = 1.0

    init(styleEngine: StyleColorEngine) {
        self.styleEngine = styleEngine
        self.commandQueue = styleEngine.metalDevice?.makeCommandQueue()
        super.init()
    }

    func updateFrame(
        jpegData: Data?,
        style: ColorStyle,
        intensity: Float,
        in view: MTKView
    ) {
        if jpegData != lastJPEGData {
            lastJPEGData = jpegData
            if let jpegData {
                currentImage = CIImage(data: jpegData)
            } else {
                currentImage = nil
            }
        }
        activeStyle = style
        activeIntensity = intensity
        view.draw()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.draw()
    }

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let commandQueue,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        let targetBounds = CGRect(origin: .zero, size: drawableSize)
        var composed = CIImage(color: .black).cropped(to: targetBounds)

        if let rawImage = currentImage, rawImage.extent.width > 0, rawImage.extent.height > 0 {
            let styled = styleEngine.applyStyle(
                to: rawImage,
                style: activeStyle,
                intensity: activeIntensity
            )
            let scale = min(drawableSize.width / styled.extent.width, drawableSize.height / styled.extent.height)
            let scaledWidth = styled.extent.width * scale
            let scaledHeight = styled.extent.height * scale
            let offsetX = (drawableSize.width - scaledWidth) / 2.0
            let offsetY = (drawableSize.height - scaledHeight) / 2.0

            let transform = CGAffineTransform(translationX: -styled.extent.origin.x, y: -styled.extent.origin.y)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: offsetX / scale, y: offsetY / scale)
            let fitted = styled.transformed(by: transform)
            composed = fitted.composited(over: composed)
        }

        styleEngine.ciContext.render(
            composed,
            to: drawable.texture,
            commandBuffer: commandBuffer,
            bounds: targetBounds,
            colorSpace: colorSpace
        )
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

#if canImport(UIKit)
struct MetalLiveViewSurface: UIViewRepresentable {
    let jpegData: Data?
    let styleEngine: StyleColorEngine
    let style: ColorStyle
    let intensity: Float

    func makeCoordinator() -> LiveViewMetalRenderer {
        LiveViewMetalRenderer(styleEngine: styleEngine)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: styleEngine.metalDevice)
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.updateFrame(
            jpegData: jpegData,
            style: style,
            intensity: intensity,
            in: uiView
        )
    }
}
#elseif canImport(AppKit)
struct MetalLiveViewSurface: NSViewRepresentable {
    let jpegData: Data?
    let styleEngine: StyleColorEngine
    let style: ColorStyle
    let intensity: Float

    func makeCoordinator() -> LiveViewMetalRenderer {
        LiveViewMetalRenderer(styleEngine: styleEngine)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: styleEngine.metalDevice)
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.updateFrame(
            jpegData: jpegData,
            style: style,
            intensity: intensity,
            in: nsView
        )
    }
}
#endif

@MainActor
public struct LiveViewScreen: View {
    @Bindable var viewModel: TetherDebugViewModel
    @State private var selectedGrid: CompositionGridOverlay = .ruleOfThirds
    @State private var selectedAspectMask: AspectRatioMask = .none

    public init(viewModel: TetherDebugViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                overlayToolbar
                recordedVideoBanner
                liveViewCanvasArea
                styleControlSection
                exposureControlBar
            }
            .padding()
            .navigationTitle("AndyCine Live View")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    private var overlayToolbar: some View {
        HStack(spacing: 6) {
            Button {
                viewModel.toggleLiveView()
            } label: {
                Label(
                    viewModel.isLiveViewActive ? "Tắt LV" : "Bật LV",
                    systemImage: viewModel.isLiveViewActive ? "video.fill" : "video.slash"
                )
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isLiveViewActive ? .orange : .accentColor)
            .disabled(!viewModel.connectionState.isConnected)

            Button {
                viewModel.toggleLiveViewRecording()
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(viewModel.isRecordingLiveView ? Color.white : Color.red)
                        .frame(width: 8, height: 8)
                    Text(viewModel.isRecordingLiveView ? formattedElapsedTime : "REC")
                        .font(.caption.monospacedDigit().weight(.bold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isRecordingLiveView ? .red : .secondary.opacity(0.35))
            .disabled(!viewModel.isLiveViewActive && !viewModel.isRecordingLiveView)

            Menu {
                ForEach(CompositionGridOverlay.allCases) { grid in
                    Button {
                        selectedGrid = grid
                    } label: {
                        if grid == selectedGrid {
                            Label(grid.rawValue, systemImage: "checkmark")
                        } else {
                            Text(grid.rawValue)
                        }
                    }
                }
            } label: {
                Label(selectedGrid.rawValue, systemImage: "grid")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)

            Menu {
                ForEach(AspectRatioMask.allCases) { mask in
                    Button {
                        selectedAspectMask = mask
                    } label: {
                        if mask == selectedAspectMask {
                            Label(mask.rawValue, systemImage: "checkmark")
                        } else {
                            Text(mask.rawValue)
                        }
                    }
                }
            } label: {
                Label(selectedAspectMask.rawValue, systemImage: "aspectratio")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)

            Spacer()

            Button {
                viewModel.triggerAutoFocus()
            } label: {
                Text("AF")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.bordered)
            .disabled(!viewModel.connectionState.isConnected)
        }
    }

    @ViewBuilder
    private var recordedVideoBanner: some View {
        if let videoURL = viewModel.recordedVideoURL {
            HStack(spacing: 8) {
                Image(systemName: "film")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(videoURL.lastPathComponent)
                        .font(.caption.monospaced().weight(.semibold))
                        .lineLimit(1)
                    if let status = viewModel.videoStatusMessage {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    viewModel.saveRecordedVideoToPhotos()
                } label: {
                    if viewModel.isSavingVideo {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Lưu Photos", systemImage: "square.and.arrow.down")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(viewModel.isSavingVideo)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        } else if let status = viewModel.videoStatusMessage {
            Text(status)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var liveViewCanvasArea: some View {
        GeometryReader { proxy in
            let frameRect = computeFittedImageRect(in: proxy.size)

            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black)

                if let jpegData = viewModel.latestLiveViewJPEGData {
                    MetalLiveViewSurface(
                        jpegData: jpegData,
                        styleEngine: viewModel.styleEngine,
                        style: viewModel.selectedStyle,
                        intensity: viewModel.styleIntensity
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "viewfinder")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(
                            viewModel.connectionState.isConnected
                                ? "Nhấn \"Bật LV\" để khởi động Live View"
                                : "Kết nối máy ảnh USB-C để dùng Live View"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Canvas { context, _ in
                    let activeCropRect = computeCropRect(inside: frameRect, mask: selectedAspectMask)
                    drawAspectMask(context: &context, frameRect: frameRect, cropRect: activeCropRect)
                    drawCompositionGrid(context: &context, rect: activeCropRect, grid: selectedGrid)
                    drawAFReticle(context: &context, frameRect: frameRect)
                }
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                handleTouchAF(at: location, frameRect: frameRect)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var styleControlSection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(viewModel.availableStyles) { style in
                            let isSelected = style.id == viewModel.selectedStyle.id
                            Button {
                                viewModel.selectColorStyle(style)
                            } label: {
                                Text(style.name)
                                    .font(.caption2.weight(isSelected ? .bold : .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        isSelected ? Color.accentColor : Color.secondary.opacity(0.18),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(isSelected ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Button {
                    viewModel.reloadColorStyles()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if !viewModel.selectedStyle.isIdentity {
                HStack(spacing: 8) {
                    Text("Cường độ \(Int((viewModel.styleIntensity * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 82, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { Double(viewModel.styleIntensity) },
                            set: { viewModel.updateStyleIntensity(Float($0)) }
                        ),
                        in: 0.0...1.0
                    )

                    Toggle(
                        "Tự lưu bản áp màu HEIF",
                        isOn: Binding(
                            get: { viewModel.autoSaveStyledCopy },
                            set: { viewModel.setAutoSaveStyledCopy($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help("Tự động lưu thêm 1 bản HEIF đã áp màu")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var exposureControlBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    propertyMenuButton(title: "Tốc", property: .shutterSpeed)
                    propertyMenuButton(title: "Khẩu", property: .aperture)
                    propertyMenuButton(title: "ISO", property: .isoSpeed)
                    propertyMenuButton(title: "EV", property: .expCompensation)
                    propertyMenuButton(title: "WB", property: .whiteBalance)
                }
            }

            Button {
                viewModel.triggerRemoteShutter()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.primary, lineWidth: 3)
                        .frame(width: 52, height: 52)
                    Circle()
                        .fill(viewModel.isTriggeringShutter ? Color.red : Color.primary)
                        .frame(width: 40, height: 40)
                }
            }
            .buttonStyle(.plain)
            .disabled(!viewModel.connectionState.isConnected || viewModel.isTriggeringShutter)
            .accessibilityLabel("Chụp ảnh")
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var formattedElapsedTime: String {
        let minutes = viewModel.recordingElapsedSeconds / 60
        let seconds = viewModel.recordingElapsedSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private func propertyMenuButton(title: String, property: CanonPTPDeviceProperty) -> some View {
        let currentRaw = viewModel.cameraProperties.currentValue(for: property)
        let currentLabel = currentRaw.map {
            CanonValueTables.formatPropertyValue(property: property, rawValue: $0)
        } ?? "--"
        let options = viewModel.cameraProperties.availableOptions(for: property)

        return Menu {
            if options.isEmpty {
                Text("Chưa có danh sách từ máy ảnh")
            } else {
                ForEach(options, id: \.self) { option in
                    Button {
                        viewModel.updateDeviceProperty(property, value: option)
                    } label: {
                        let label = CanonValueTables.formatPropertyValue(property: property, rawValue: option)
                        if option == currentRaw {
                            Label(label, systemImage: "checkmark")
                        } else {
                            Text(label)
                        }
                    }
                }
            }
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(currentLabel)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .frame(minWidth: 56)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
        }
        .disabled(!viewModel.connectionState.isConnected)
    }

    private func handleTouchAF(at location: CGPoint, frameRect: CGRect) {
        guard viewModel.connectionState.isConnected,
              frameRect.width > 0,
              frameRect.height > 0 else {
            return
        }

        let clampedX = min(max(location.x, frameRect.minX), frameRect.maxX)
        let clampedY = min(max(location.y, frameRect.minY), frameRect.maxY)
        let normalizedX = Double((clampedX - frameRect.minX) / frameRect.width)
        let normalizedY = Double((clampedY - frameRect.minY) / frameRect.height)

        viewModel.setTouchAFPosition(normalizedX: normalizedX, normalizedY: normalizedY)
    }

    private func computeFittedImageRect(in containerSize: CGSize) -> CGRect {
        let aspect: CGFloat
        if let coord = viewModel.latestLiveViewFrame?.coordinateSize,
           coord.width > 0,
           coord.height > 0 {
            aspect = CGFloat(coord.width) / CGFloat(coord.height)
        } else {
            aspect = 3.0 / 2.0
        }

        guard containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }

        let containerAspect = containerSize.width / containerSize.height
        if containerAspect > aspect {
            let fittedHeight = containerSize.height
            let fittedWidth = fittedHeight * aspect
            return CGRect(
                x: (containerSize.width - fittedWidth) / 2.0,
                y: 0,
                width: fittedWidth,
                height: fittedHeight
            )
        } else {
            let fittedWidth = containerSize.width
            let fittedHeight = fittedWidth / aspect
            return CGRect(
                x: 0,
                y: (containerSize.height - fittedHeight) / 2.0,
                width: fittedWidth,
                height: fittedHeight
            )
        }
    }

    private func computeCropRect(inside frameRect: CGRect, mask: AspectRatioMask) -> CGRect {
        guard let targetRatio = mask.ratio, frameRect.width > 0, frameRect.height > 0 else {
            return frameRect
        }

        let frameRatio = frameRect.width / frameRect.height
        if frameRatio > targetRatio {
            let cropHeight = frameRect.height
            let cropWidth = cropHeight * targetRatio
            return CGRect(
                x: frameRect.midX - cropWidth / 2.0,
                y: frameRect.minY,
                width: cropWidth,
                height: cropHeight
            )
        } else {
            let cropWidth = frameRect.width
            let cropHeight = cropWidth / targetRatio
            return CGRect(
                x: frameRect.minX,
                y: frameRect.midY - cropHeight / 2.0,
                width: cropWidth,
                height: cropHeight
            )
        }
    }

    private func drawAspectMask(
        context: inout GraphicsContext,
        frameRect: CGRect,
        cropRect: CGRect
    ) {
        guard selectedAspectMask != .none, cropRect != frameRect else { return }

        var maskPath = Path()
        maskPath.addRect(frameRect)
        maskPath.addRect(cropRect)
        context.fill(maskPath, with: .color(Color.black.opacity(0.55)), style: FillStyle(eoFill: true))
        context.stroke(Path(cropRect), with: .color(Color.white.opacity(0.85)), lineWidth: 1.5)
    }

    private func drawCompositionGrid(
        context: inout GraphicsContext,
        rect: CGRect,
        grid: CompositionGridOverlay
    ) {
        guard rect.width > 0, rect.height > 0 else { return }
        let lineColor = Color.white.opacity(0.55)

        switch grid {
        case .none:
            return

        case .ruleOfThirds:
            var path = Path()
            for factor in [1.0 / 3.0, 2.0 / 3.0] {
                let x = rect.minX + rect.width * factor
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))

                let y = rect.minY + rect.height * factor
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.stroke(path, with: .color(lineColor), lineWidth: 1)

        case .goldenRatio:
            let phiInverse: CGFloat = 0.381966
            var path = Path()
            for factor in [phiInverse, 1.0 - phiInverse] {
                let x = rect.minX + rect.width * factor
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))

                let y = rect.minY + rect.height * factor
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.stroke(path, with: .color(lineColor), lineWidth: 1)

        case .fibonacciSpiral:
            drawFibonacciSpiral(context: &context, rect: rect, color: lineColor)
        }
    }

    private func drawFibonacciSpiral(
        context: inout GraphicsContext,
        rect: CGRect,
        color: Color
    ) {
        let phi: CGFloat = 1.61803398875
        var remaining = rect
        var dividerPath = Path()
        var spiralPath = Path()

        for step in 0..<7 {
            let direction = step % 4
            switch direction {
            case 0:
                let squareSize = min(remaining.height, remaining.width / phi)
                let splitX = remaining.minX + squareSize
                dividerPath.move(to: CGPoint(x: splitX, y: remaining.minY))
                dividerPath.addLine(to: CGPoint(x: splitX, y: remaining.maxY))
                spiralPath.addArc(
                    center: CGPoint(x: splitX, y: remaining.maxY),
                    radius: squareSize,
                    startAngle: .degrees(180),
                    endAngle: .degrees(270),
                    clockwise: false
                )
                remaining = CGRect(
                    x: splitX,
                    y: remaining.minY,
                    width: max(0, remaining.width - squareSize),
                    height: remaining.height
                )

            case 1:
                let squareSize = min(remaining.width, remaining.height / phi)
                let splitY = remaining.minY + squareSize
                dividerPath.move(to: CGPoint(x: remaining.minX, y: splitY))
                dividerPath.addLine(to: CGPoint(x: remaining.maxX, y: splitY))
                spiralPath.addArc(
                    center: CGPoint(x: remaining.minX, y: splitY),
                    radius: squareSize,
                    startAngle: .degrees(270),
                    endAngle: .degrees(360),
                    clockwise: false
                )
                remaining = CGRect(
                    x: remaining.minX,
                    y: splitY,
                    width: remaining.width,
                    height: max(0, remaining.height - squareSize)
                )

            case 2:
                let squareSize = min(remaining.height, remaining.width / phi)
                let splitX = remaining.maxX - squareSize
                dividerPath.move(to: CGPoint(x: splitX, y: remaining.minY))
                dividerPath.addLine(to: CGPoint(x: splitX, y: remaining.maxY))
                spiralPath.addArc(
                    center: CGPoint(x: splitX, y: remaining.minY),
                    radius: squareSize,
                    startAngle: .degrees(0),
                    endAngle: .degrees(90),
                    clockwise: false
                )
                remaining = CGRect(
                    x: remaining.minX,
                    y: remaining.minY,
                    width: max(0, remaining.width - squareSize),
                    height: remaining.height
                )

            default:
                let squareSize = min(remaining.width, remaining.height / phi)
                let splitY = remaining.maxY - squareSize
                dividerPath.move(to: CGPoint(x: remaining.minX, y: splitY))
                dividerPath.addLine(to: CGPoint(x: remaining.maxX, y: splitY))
                spiralPath.addArc(
                    center: CGPoint(x: remaining.maxX, y: splitY),
                    radius: squareSize,
                    startAngle: .degrees(90),
                    endAngle: .degrees(180),
                    clockwise: false
                )
                remaining = CGRect(
                    x: remaining.minX,
                    y: remaining.minY,
                    width: remaining.width,
                    height: max(0, remaining.height - squareSize)
                )
            }
        }

        context.stroke(dividerPath, with: .color(color.opacity(0.45)), lineWidth: 0.75)
        context.stroke(spiralPath, with: .color(Color.yellow.opacity(0.8)), lineWidth: 1.5)
    }

    private func drawAFReticle(context: inout GraphicsContext, frameRect: CGRect) {
        if let normalized = viewModel.latestLiveViewFrame?.afRect?.normalizedRect {
            let afBox = CGRect(
                x: frameRect.minX + CGFloat(normalized.x) * frameRect.width,
                y: frameRect.minY + CGFloat(normalized.y) * frameRect.height,
                width: CGFloat(normalized.width) * frameRect.width,
                height: CGFloat(normalized.height) * frameRect.height
            )
            context.stroke(Path(afBox), with: .color(.green), lineWidth: 2)
            return
        }

        if let tapPoint = viewModel.tappedAFPoint {
            let boxSize: CGFloat = 48
            let centerX = frameRect.minX + tapPoint.x * frameRect.width
            let centerY = frameRect.minY + tapPoint.y * frameRect.height
            let afBox = CGRect(
                x: centerX - boxSize / 2.0,
                y: centerY - boxSize / 2.0,
                width: boxSize,
                height: boxSize
            )
            context.stroke(Path(afBox), with: .color(.yellow), lineWidth: 2)
        }
    }
}
