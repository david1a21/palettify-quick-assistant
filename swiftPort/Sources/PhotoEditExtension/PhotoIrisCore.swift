import CoreImage
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 照片编辑扩展专用的 Iris 原生调色核心。
/// 与主 App 内的 NativeIrisEditorView 渲染逻辑保持一致，但不依赖 StylePortCore、
/// MediaPipe 或任何 App Group，以控制扩展内存与重签复杂度。

struct PEIrisSettings: Equatable, Codable {
    var exposure: Double = 0
    var brightness: Double = 0
    var contrast: Double = 1
    var saturation: Double = 1
    var warmth: Double = 0
    var tint: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var sharpness: Double = 0
    var vignette: Double = 0
    var grain: Double = 0

    static let neutral = PEIrisSettings()
}

enum PEIrisFilter: String, CaseIterable, Identifiable, Codable {
    case original, fresh, warm, cool, mono, noir, fade, chrome, sepia

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "原图"
        case .fresh: return "清透"
        case .warm: return "暖光"
        case .cool: return "冷调"
        case .mono: return "黑白"
        case .noir: return "暗调"
        case .fade: return "褪色"
        case .chrome: return "铬彩"
        case .sepia: return "复古"
        }
    }
}

enum PEIrisPadMode: String, CaseIterable, Identifiable, Codable {
    case classic, vivid, natural, cinema, mono, cream, noir, sunset

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return "经典"
        case .vivid: return "鲜艳"
        case .natural: return "通透"
        case .cinema: return "电影"
        case .mono: return "黑白"
        case .cream: return "奶油"
        case .noir: return "暗调"
        case .sunset: return "日落"
        }
    }

    var detail: String {
        switch self {
        case .classic: return "横向色温与浓淡，纵向亮度和反差，最接近系统调色盘直觉。"
        case .vivid: return "提高饱和与鲜明感，同时压制高光，适合街景和日常。"
        case .natural: return "轻去雾、柔化亮部，只做轻微通透增强。"
        case .cinema: return "冷暖倾向、暗部层次和轻暗角，模拟电影感。"
        case .mono: return "离开中心逐渐转为银盐黑白，并加入颗粒与反差。"
        case .cream: return "抬升暗部、降低对比，形成柔和奶油高调。"
        case .noir: return "压暗、增强反差和暗角，适合冷峻厚重的照片。"
        case .sunset: return "暖金高光与轻微品红，强化日落氛围。"
        }
    }

    var cornerLabels: (String, String, String, String) {
        switch self {
        case .classic: return ("亮·淡", "亮·浓", "暗·冷", "暗·暖")
        case .vivid: return ("清透", "浓艳", "沉稳", "厚重")
        case .natural: return ("清透", "温润", "沉静", "柔和")
        case .cinema: return ("青影", "金光", "冷暗", "浓影")
        case .mono: return ("冷银高调", "暖棕高调", "冷银低调", "暖棕低调")
        case .cream: return ("清透", "暖奶", "柔雾", "奶油")
        case .noir: return ("冷峻轻敛", "暖厚轻敛", "冷峻浓郁", "暖厚浓郁")
        case .sunset: return ("薄暮亮", "熔金亮", "薄暮沉", "熔金沉")
        }
    }

    var surfaceColors: [Color] {
        switch self {
        case .cinema:
            return [
                Color(red: 0.18, green: 0.42, blue: 0.52),
                Color(red: 0.36, green: 0.55, blue: 0.58),
                Color(red: 0.72, green: 0.58, blue: 0.42),
                Color(red: 0.90, green: 0.62, blue: 0.30)
            ]
        case .mono, .noir:
            return [
                Color(red: 0.34, green: 0.38, blue: 0.42),
                Color(red: 0.58, green: 0.58, blue: 0.56),
                Color(red: 0.42, green: 0.38, blue: 0.35),
                Color(red: 0.16, green: 0.15, blue: 0.15)
            ]
        case .cream:
            return [
                Color(red: 0.78, green: 0.84, blue: 0.86),
                Color(red: 0.92, green: 0.86, blue: 0.76),
                Color(red: 0.86, green: 0.74, blue: 0.68),
                Color(red: 0.76, green: 0.62, blue: 0.54)
            ]
        case .sunset:
            return [
                Color(red: 0.30, green: 0.42, blue: 0.62),
                Color(red: 0.72, green: 0.42, blue: 0.52),
                Color(red: 0.95, green: 0.55, blue: 0.28),
                Color(red: 1.00, green: 0.78, blue: 0.34)
            ]
        default:
            return [
                Color(red: 0.28, green: 0.55, blue: 0.92),
                Color(red: 0.36, green: 0.72, blue: 0.70),
                Color(red: 0.86, green: 0.70, blue: 0.42),
                Color(red: 0.92, green: 0.48, blue: 0.34)
            ]
        }
    }

    func apply(x rawX: Double, y rawY: Double, intensity: Double, to settings: inout PEIrisSettings) {
        let x = rawX * intensity
        let y = rawY * intensity
        let radius = min(1, hypot(rawX, rawY)) * intensity

        settings.exposure = 0
        settings.brightness = 0
        settings.contrast = 1
        settings.saturation = 1
        settings.warmth = 0
        settings.tint = 0
        settings.highlights = 0
        settings.shadows = 0
        settings.vignette = 0
        settings.grain = 0

        switch self {
        case .classic:
            settings.warmth = 0.24 * x
            settings.saturation = 1 + 0.10 * x
            settings.brightness = 0.035 * y
            settings.contrast = 1 - 0.10 * y
        case .vivid:
            settings.warmth = 0.04 * x
            settings.saturation = 1 + 0.26 * x
            settings.brightness = 0.035 * y
            settings.contrast = 1 - 0.13 * y
            settings.highlights = 0.10 * radius
        case .natural:
            settings.saturation = 1 + 0.08 * x
            settings.brightness = 0.04 * y
            settings.contrast = 1 - 0.08 * y
            settings.highlights = 0.08 * radius
        case .cinema:
            settings.warmth = 0.18 * x
            settings.contrast = 1 - 0.16 * y
            settings.highlights = 0.06 * radius
            settings.shadows = 0.10 * radius
            settings.vignette = 0.12 * max(0, -y)
        case .mono:
            settings.saturation = max(0, 1 - radius)
            settings.warmth = 0.10 * x
            settings.contrast = 1 + 0.10 * max(0, -y) - 0.05 * max(0, y)
            settings.grain = 0.10 * radius
        case .cream:
            settings.warmth = 0.08 * x
            settings.brightness = 0.06 * y
            settings.contrast = 1 - 0.14 * y
            settings.shadows = 0.16 * max(0, y)
        case .noir:
            settings.warmth = 0.10 * x
            settings.exposure = 0.10 * y
            settings.contrast = 1 - 0.22 * y
            settings.vignette = 0.34 * max(0, -y)
            settings.grain = 0.06 * radius
        case .sunset:
            settings.warmth = 0.24 * x
            settings.tint = 0.06 * x
            settings.saturation = 1 + 0.10 * x
            settings.brightness = 0.025 * y
            settings.highlights = 0.10 * radius
        }
    }
}

/// 随 PHAdjustmentData 持久化的完整面板状态，扩展再次编辑时原样还原。
struct PEIrisState: Equatable, Codable {
    var filter: PEIrisFilter
    var settings: PEIrisSettings
    var padMode: PEIrisPadMode
    var padX: Double
    var padY: Double
    var padIntensity: Double
    var padTouched: Bool

    static let initial = PEIrisState(
        filter: .original,
        settings: .neutral,
        padMode: .classic,
        padX: 0, padY: 0, padIntensity: 1, padTouched: false
    )

    /// 对比原图 / 生成无效果缩略图时使用。
    static let neutralRender = PEIrisState(
        filter: .original,
        settings: .neutral,
        padMode: .classic,
        padX: 0, padY: 0, padIntensity: 1, padTouched: false
    )
}

enum PEIrisRenderer {
    private static let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .cacheIntermediates: false
    ])

    static func render(
        _ image: UIImage,
        maxDimension: CGFloat?,
        state: PEIrisState
    ) -> UIImage? {
        guard let initial = CIImage(image: image),
              let output = makeOutput(initial, maxDimension: maxDimension, state: state),
              let cgImage = context.createCGImage(output, from: output.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: image.scale, orientation: .up)
    }

    /// 全分辨率渲染，返回 CGImage 供 PHContentEditingOutput 编码。
    static func renderFullCGImage(source: CIImage, state: PEIrisState) -> CGImage? {
        guard let output = makeOutput(source, maxDimension: nil, state: state) else { return nil }
        return context.createCGImage(output, from: output.extent)
    }

    /// 按系统给定 renderedContentURL 的扩展名编码（HEIC 或 JPEG）。
    static func write(_ cgImage: CGImage, to url: URL, quality: CGFloat = 0.95) throws {
        let ext = url.pathExtension.lowercased()
        let uti: CFString
        if ext == "heic" || ext == "heif" {
            uti = UTType.heic.identifier as CFString
        } else {
            uti = UTType.jpeg.identifier as CFString
        }

        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil) else {
            throw PEIrisRenderError.destinationCreateFailed
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        if !CGImageDestinationFinalize(destination) {
            throw PEIrisRenderError.finalizeFailed
        }
    }

    enum PEIrisRenderError: Error {
        case destinationCreateFailed
        case finalizeFailed
    }

    private static func makeOutput(
        _ initialImage: CIImage,
        maxDimension: CGFloat?,
        state: PEIrisState
    ) -> CIImage? {
        var ciImage = initialImage

        if let maxDimension {
            let longest = max(ciImage.extent.width, ciImage.extent.height)
            if longest > maxDimension {
                let scale = maxDimension / longest
                ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
        }

        let settings = state.settings
        ciImage = applyPreset(state.filter, to: ciImage)
        ciImage = applyWarmth(settings.warmth, to: ciImage)
        ciImage = applyTint(settings.tint, to: ciImage)

        if settings.highlights > 0.001 || settings.shadows > 0.001 {
            ciImage = applyFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 1.0 - settings.highlights * 0.82,
                "inputShadowAmount": settings.shadows
            ], to: ciImage)
        }

        ciImage = applyFilter("CIExposureAdjust", parameters: [
            kCIInputEVKey: settings.exposure
        ], to: ciImage)
        ciImage = applyFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: settings.brightness,
            kCIInputContrastKey: settings.contrast,
            kCIInputSaturationKey: settings.saturation
        ], to: ciImage)

        if settings.sharpness > 0.001 {
            ciImage = applyFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: settings.sharpness
            ], to: ciImage)
        }
        if settings.vignette > 0.001 {
            ciImage = applyFilter("CIVignette", parameters: [
                kCIInputIntensityKey: settings.vignette * 1.15,
                kCIInputRadiusKey: 1.55
            ], to: ciImage)
        }
        if settings.grain > 0.001 {
            ciImage = applyGrain(settings.grain, to: ciImage)
        }
        return ciImage
    }

    private static func applyPreset(_ filter: PEIrisFilter, to image: CIImage) -> CIImage {
        switch filter {
        case .original:
            return image
        case .fresh:
            let warmed = applyWarmth(0.12, to: image)
            return applyFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: 0.015,
                kCIInputContrastKey: 1.045,
                kCIInputSaturationKey: 1.12
            ], to: warmed)
        case .warm:
            let warmed = applyWarmth(0.42, to: image)
            return applyFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1.03,
                kCIInputSaturationKey: 1.06
            ], to: warmed)
        case .cool:
            let cooled = applyWarmth(-0.42, to: image)
            return applyFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1.04,
                kCIInputSaturationKey: 1.05
            ], to: cooled)
        case .mono:
            return applyFilter("CIPhotoEffectMono", parameters: [:], to: image)
        case .noir:
            let noir = applyFilter("CIPhotoEffectNoir", parameters: [:], to: image)
            return applyFilter("CIVignette", parameters: [
                kCIInputIntensityKey: 0.55,
                kCIInputRadiusKey: 1.35
            ], to: noir)
        case .fade:
            return applyFilter("CIPhotoEffectFade", parameters: [:], to: image)
        case .chrome:
            return applyFilter("CIPhotoEffectChrome", parameters: [:], to: image)
        case .sepia:
            return applyFilter("CISepiaTone", parameters: [
                kCIInputIntensityKey: 0.72
            ], to: image)
        }
    }

    private static func applyWarmth(_ amount: Double, to image: CIImage) -> CIImage {
        guard abs(amount) > 0.001 else { return image }
        let red = 1.0 + amount * 0.09
        let blue = 1.0 - amount * 0.09
        return applyFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ], to: image)
    }

    private static func applyTint(_ amount: Double, to image: CIImage) -> CIImage {
        guard abs(amount) > 0.001 else { return image }
        let redBlue = 1.0 + amount * 0.045
        let green = 1.0 - amount * 0.045
        return applyFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: redBlue, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: green, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: redBlue, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ], to: image)
    }

    private static func applyGrain(_ amount: Double, to image: CIImage) -> CIImage {
        let extent = image.extent
        guard extent.width > 1, extent.height > 1,
              let random = CIFilter(name: "CIRandomGenerator")?.outputImage else {
            return image
        }

        let noise = applyFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: amount * 0.16)
        ], to: random.cropped(to: extent))

        guard let blend = CIFilter(name: "CIOverlayBlendMode") else { return image }
        blend.setValue(noise, forKey: kCIInputImageKey)
        blend.setValue(image, forKey: kCIInputBackgroundImageKey)
        return (blend.outputImage ?? image).cropped(to: extent)
    }

    private static func applyFilter(
        _ name: String,
        parameters: [String: Any],
        to image: CIImage
    ) -> CIImage {
        guard let filter = CIFilter(name: name) else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        for (key, value) in parameters {
            filter.setValue(value, forKey: key)
        }
        return filter.outputImage ?? image
    }
}

struct PEIrisSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String

    var body: some View {
        VStack(spacing: 3) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(text)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
                .tint(.accentColor)
        }
        .frame(minHeight: 38)
    }
}

struct PEIrisColorPad: View {
    @Binding var x: Double
    @Binding var y: Double
    let colors: [Color]
    let labels: (String, String, String, String)

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            let radius = side / 2 - 15
            let knobX = side / 2 + CGFloat(x) * radius
            let knobY = side / 2 - CGFloat(y) * radius

            ZStack {
                Circle()
                    .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))

                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.42),
                                Color.white.opacity(0.04),
                                Color.black.opacity(0.34)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .blendMode(.softLight)

                Circle().stroke(Color.white.opacity(0.22), lineWidth: 1)

                Path { path in
                    path.move(to: CGPoint(x: side / 2, y: 12))
                    path.addLine(to: CGPoint(x: side / 2, y: side - 12))
                    path.move(to: CGPoint(x: 12, y: side / 2))
                    path.addLine(to: CGPoint(x: side - 12, y: side / 2))
                }
                .stroke(Color.white.opacity(0.20), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))

                VStack {
                    HStack {
                        padLabel(labels.0)
                        Spacer()
                        padLabel(labels.1)
                    }
                    Spacer()
                    HStack {
                        padLabel(labels.2)
                        Spacer()
                        padLabel(labels.3)
                    }
                }
                .padding(9)

                Circle()
                    .fill(Color.white)
                    .frame(width: 23, height: 23)
                    .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
                    .overlay { Circle().stroke(Color.black.opacity(0.16), lineWidth: 1) }
                    .position(x: knobX, y: knobY)
            }
            .frame(width: side, height: side)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let dx = value.location.x - side / 2
                        let dy = value.location.y - side / 2
                        let distance = hypot(dx, dy)
                        let scale = distance > radius ? radius / distance : 1
                        x = Double((dx * scale) / radius)
                        y = Double((-dy * scale) / radius)
                    }
            )
        }
        .accessibilityLabel("二维调色盘")
    }

    private func padLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .bold))
            .lineLimit(1)
            .foregroundStyle(.white.opacity(0.92))
            .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
    }
}
