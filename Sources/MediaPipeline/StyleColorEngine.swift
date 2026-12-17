import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Metal
import os
import simd

public enum BuiltInColorPreset: String, CaseIterable, Sendable, Equatable, Hashable {
    case filmClassic
    case tealAndOrange
    case bwHighContrast
    case warmFB
    case cleanPortrait

    public var displayName: String {
        switch self {
        case .filmClassic: return "Film Classic"
        case .tealAndOrange: return "Teal & Orange"
        case .bwHighContrast: return "B&W Contrast"
        case .warmFB: return "Warm F&B"
        case .cleanPortrait: return "Clean Portrait"
        }
    }

    public var fileSuffix: String {
        switch self {
        case .filmClassic: return "FilmClassic"
        case .tealAndOrange: return "TealOrange"
        case .bwHighContrast: return "BWContrast"
        case .warmFB: return "WarmFB"
        case .cleanPortrait: return "CleanPortrait"
        }
    }
}

public enum ColorStyleSource: Sendable, Equatable, Hashable {
    case none
    case builtIn(BuiltInColorPreset)
    case cubeFile(URL)
}

public struct ColorStyle: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let fileSuffix: String
    public let source: ColorStyleSource

    public static let original = ColorStyle(
        id: "builtin.original",
        name: "Gốc",
        fileSuffix: "Original",
        source: .none
    )

    public var isIdentity: Bool {
        source == .none
    }

    public init(id: String, name: String, fileSuffix: String, source: ColorStyleSource) {
        self.id = id
        self.name = name
        self.fileSuffix = fileSuffix
        self.source = source
    }

    public static func makeBuiltInStyles() -> [ColorStyle] {
        [.original] + BuiltInColorPreset.allCases.map { preset in
            ColorStyle(
                id: "builtin.\(preset.rawValue)",
                name: preset.displayName,
                fileSuffix: preset.fileSuffix,
                source: .builtIn(preset)
            )
        }
    }

    public static func makeCubeStyle(from url: URL) -> ColorStyle {
        let stem = url.deletingPathExtension().lastPathComponent
        let sanitizedSuffix = stem
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined()
        return ColorStyle(
            id: "cube.\(url.standardizedFileURL.path)",
            name: stem,
            fileSuffix: sanitizedSuffix.isEmpty ? "LUT" : sanitizedSuffix,
            source: .cubeFile(url)
        )
    }
}

public struct EncodedImageOutput: Sendable, Equatable {
    public let data: Data
    public let fileExtension: String
    public let isHEIF: Bool

    public init(data: Data, fileExtension: String, isHEIF: Bool) {
        self.data = data
        self.fileExtension = fileExtension
        self.isHEIF = isHEIF
    }
}

public final class StyleColorEngine: @unchecked Sendable {
    public static let shared = StyleColorEngine()

    public let metalDevice: MTLDevice?
    public let ciContext: CIContext

    private let colorSpace: CGColorSpace
    private let lutCacheLock = OSAllocatedUnfairLock<[URL: CubeLUTData]>(initialState: [:])

    public init(metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.metalDevice = metalDevice
        self.colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let metalDevice {
            self.ciContext = CIContext(
                mtlDevice: metalDevice,
                options: [
                    .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
                    .cacheIntermediates: false
                ]
            )
        } else {
            self.ciContext = CIContext(options: [.cacheIntermediates: false])
        }
    }

    public func loadAvailableStyles(
        bundle: Bundle? = nil,
        documentsDirectory: URL? = nil
    ) -> [ColorStyle] {
        var styles = ColorStyle.makeBuiltInStyles()
        var discoveredURLs: [URL] = []

        if let bundle, let resourceURLs = bundle.urls(forResourcesWithExtension: "cube", subdirectory: nil) {
            discoveredURLs.append(contentsOf: resourceURLs)
        }

        let docsURL = documentsDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        if let docsURL {
            discoveredURLs.append(contentsOf: scanCubeFiles(in: docsURL))
            let lutsSubdir = docsURL.appendingPathComponent("LUTs", isDirectory: true)
            if FileManager.default.fileExists(atPath: lutsSubdir.path) {
                discoveredURLs.append(contentsOf: scanCubeFiles(in: lutsSubdir))
            }
        }

        var seenPaths = Set<String>()
        let uniqueSorted = discoveredURLs
            .filter { seenPaths.insert($0.standardizedFileURL.path).inserted }
            .sorted {
                $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
            }

        for url in uniqueSorted {
            styles.append(ColorStyle.makeCubeStyle(from: url))
        }
        return styles
    }

    public func applyStyle(
        to ciImage: CIImage,
        style: ColorStyle,
        intensity: Float = 1.0
    ) -> CIImage {
        let clampedIntensity = min(max(intensity, 0.0), 1.0)
        guard !style.isIdentity, clampedIntensity > 0.001 else {
            return ciImage
        }

        let styledImage: CIImage
        switch style.source {
        case .none:
            return ciImage

        case .builtIn(let preset):
            styledImage = applyBuiltInPreset(preset, to: ciImage)

        case .cubeFile(let url):
            guard let lut = loadCachedLUT(at: url) else {
                return ciImage
            }
            styledImage = applyCubeLUT(lut, to: ciImage)
        }

        guard clampedIntensity < 0.999 else {
            return styledImage.cropped(to: ciImage.extent)
        }

        return blendImages(base: ciImage, overlay: styledImage, amount: clampedIntensity)
    }

    public func renderStyledHEIF(
        from imageData: Data,
        style: ColorStyle,
        intensity: Float = 1.0,
        quality: CGFloat = 0.85
    ) -> Data? {
        guard let sourceImage = CIImage(data: imageData, options: [.applyOrientationProperty: true]) else {
            return nil
        }

        let outputImage = applyStyle(to: sourceImage, style: style, intensity: intensity)
        let targetSpace = resolveOutputColorSpace(for: sourceImage)
        let clampedQuality = min(max(quality, 0.1), 1.0)
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): clampedQuality
        ]
        return ciContext.heifRepresentation(
            of: outputImage,
            format: .RGBA8,
            colorSpace: targetSpace,
            options: options
        )
    }

    public func renderStyledJPEG(
        from jpegData: Data,
        style: ColorStyle,
        intensity: Float = 1.0,
        compressionQuality: Float = 0.88
    ) -> Data? {
        guard let sourceImage = CIImage(data: jpegData, options: [.applyOrientationProperty: true]) else {
            return nil
        }

        let outputImage = applyStyle(to: sourceImage, style: style, intensity: intensity)
        let targetSpace = resolveOutputColorSpace(for: sourceImage)
        let quality = min(max(compressionQuality, 0.1), 1.0)
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality
        ]
        return ciContext.jpegRepresentation(of: outputImage, colorSpace: targetSpace, options: options)
    }

    public func renderCompressedImage(
        from imageData: Data,
        style: ColorStyle = .original,
        intensity: Float = 1.0,
        heifQuality: CGFloat = 0.85,
        jpegFallbackQuality: CGFloat = 0.88
    ) -> EncodedImageOutput? {
        if let heifData = renderStyledHEIF(
            from: imageData,
            style: style,
            intensity: intensity,
            quality: heifQuality
        ) {
            return EncodedImageOutput(data: heifData, fileExtension: "HEIC", isHEIF: true)
        }

        if let jpegData = renderStyledJPEG(
            from: imageData,
            style: style,
            intensity: intensity,
            compressionQuality: Float(jpegFallbackQuality)
        ) {
            return EncodedImageOutput(data: jpegData, fileExtension: "JPG", isHEIF: false)
        }

        return nil
    }

    private func resolveOutputColorSpace(for image: CIImage) -> CGColorSpace {
        if let sourceSpace = image.colorSpace,
           sourceSpace.name == CGColorSpace.displayP3,
           let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) {
            return displayP3
        }
        return colorSpace
    }

    public func clearLUTCache() {
        lutCacheLock.withLock { $0.removeAll() }
    }

    private func loadCachedLUT(at url: URL) -> CubeLUTData? {
        if let cached = lutCacheLock.withLock({ $0[url] }) {
            return cached
        }
        guard let parsed = try? CubeLUTParser.parseCubeFile(at: url) else {
            return nil
        }
        lutCacheLock.withLock { $0[url] = parsed }
        return parsed
    }

    private func applyCubeLUT(_ lut: CubeLUTData, to image: CIImage) -> CIImage {
        var prepared = image
        if lut.hasCustomDomain {
            prepared = normalizeInputDomain(
                image: image,
                domainMin: lut.domainMin,
                domainMax: lut.domainMax
            )
        }

        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = prepared
        filter.cubeDimension = Float(lut.dimension)
        filter.cubeData = lut.cubeData
        filter.colorSpace = colorSpace
        return filter.outputImage ?? image
    }

    private func normalizeInputDomain(
        image: CIImage,
        domainMin: SIMD3<Float>,
        domainMax: SIMD3<Float>
    ) -> CIImage {
        let span = domainMax - domainMin
        let scaleR = CGFloat(1.0 / span.x)
        let scaleG = CGFloat(1.0 / span.y)
        let scaleB = CGFloat(1.0 / span.z)

        let filter = CIFilter.colorMatrix()
        filter.inputImage = image
        filter.rVector = CIVector(x: scaleR, y: 0, z: 0, w: 0)
        filter.gVector = CIVector(x: 0, y: scaleG, z: 0, w: 0)
        filter.bVector = CIVector(x: 0, y: 0, z: scaleB, w: 0)
        filter.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        filter.biasVector = CIVector(
            x: -CGFloat(domainMin.x) * scaleR,
            y: -CGFloat(domainMin.y) * scaleG,
            z: -CGFloat(domainMin.z) * scaleB,
            w: 0
        )
        return filter.outputImage ?? image
    }

    private func applyBuiltInPreset(_ preset: BuiltInColorPreset, to image: CIImage) -> CIImage {
        switch preset {
        case .filmClassic:
            let tone = CIFilter.toneCurve()
            tone.inputImage = image
            tone.point0 = CGPoint(x: 0.0, y: 0.04)
            tone.point1 = CGPoint(x: 0.25, y: 0.23)
            tone.point2 = CGPoint(x: 0.5, y: 0.52)
            tone.point3 = CGPoint(x: 0.75, y: 0.78)
            tone.point4 = CGPoint(x: 1.0, y: 0.96)

            let temp = CIFilter.temperatureAndTint()
            temp.inputImage = tone.outputImage ?? image
            temp.neutral = CIVector(x: 6500, y: 0)
            temp.targetNeutral = CIVector(x: 5900, y: 8)

            let controls = CIFilter.colorControls()
            controls.inputImage = temp.outputImage ?? image
            controls.saturation = 0.92
            controls.contrast = 1.08
            return controls.outputImage ?? image

        case .tealAndOrange:
            let matrix = CIFilter.colorMatrix()
            matrix.inputImage = image
            matrix.rVector = CIVector(x: 1.12, y: 0.04, z: -0.06, w: 0)
            matrix.gVector = CIVector(x: 0.0, y: 1.0, z: 0.04, w: 0)
            matrix.bVector = CIVector(x: -0.08, y: 0.06, z: 1.10, w: 0)
            matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            matrix.biasVector = CIVector(x: 0.01, y: 0.0, z: 0.02, w: 0)

            let controls = CIFilter.colorControls()
            controls.inputImage = matrix.outputImage ?? image
            controls.saturation = 1.12
            controls.contrast = 1.14
            return controls.outputImage ?? image

        case .bwHighContrast:
            let noir = CIFilter.photoEffectNoir()
            noir.inputImage = image

            let controls = CIFilter.colorControls()
            controls.inputImage = noir.outputImage ?? image
            controls.contrast = 1.22
            controls.brightness = -0.02
            return controls.outputImage ?? image

        case .warmFB:
            let temp = CIFilter.temperatureAndTint()
            temp.inputImage = image
            temp.neutral = CIVector(x: 6500, y: 0)
            temp.targetNeutral = CIVector(x: 5400, y: 12)

            let vibrance = CIFilter.vibrance()
            vibrance.inputImage = temp.outputImage ?? image
            vibrance.amount = 0.35

            let controls = CIFilter.colorControls()
            controls.inputImage = vibrance.outputImage ?? image
            controls.contrast = 1.08
            controls.brightness = 0.02
            return controls.outputImage ?? image

        case .cleanPortrait:
            let tone = CIFilter.toneCurve()
            tone.inputImage = image
            tone.point0 = CGPoint(x: 0.0, y: 0.02)
            tone.point1 = CGPoint(x: 0.25, y: 0.27)
            tone.point2 = CGPoint(x: 0.5, y: 0.54)
            tone.point3 = CGPoint(x: 0.75, y: 0.79)
            tone.point4 = CGPoint(x: 1.0, y: 1.0)

            let temp = CIFilter.temperatureAndTint()
            temp.inputImage = tone.outputImage ?? image
            temp.neutral = CIVector(x: 6500, y: 0)
            temp.targetNeutral = CIVector(x: 6200, y: 6)

            let controls = CIFilter.colorControls()
            controls.inputImage = temp.outputImage ?? image
            controls.saturation = 0.96
            controls.contrast = 0.97
            return controls.outputImage ?? image
        }
    }

    private func blendImages(base: CIImage, overlay: CIImage, amount: Float) -> CIImage {
        let alphaMatrix = CIFilter.colorMatrix()
        alphaMatrix.inputImage = overlay
        alphaMatrix.rVector = CIVector(x: 1, y: 0, z: 0, w: 0)
        alphaMatrix.gVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        alphaMatrix.bVector = CIVector(x: 0, y: 0, z: 1, w: 0)
        alphaMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: CGFloat(amount))
        alphaMatrix.biasVector = CIVector(x: 0, y: 0, z: 0, w: 0)

        let composite = CIFilter.sourceOverCompositing()
        composite.inputImage = alphaMatrix.outputImage ?? overlay
        composite.backgroundImage = base
        return (composite.outputImage ?? overlay).cropped(to: base.extent)
    }

    private func scanCubeFiles(in directory: URL) -> [URL] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return contents.filter { $0.pathExtension.lowercased() == "cube" }
    }
}
