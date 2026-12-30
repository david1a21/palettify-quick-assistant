import CoreImage
import Photos
import PhotosUI
import SwiftUI
import UIKit

struct NativeIrisEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var pickerItem: PhotosPickerItem?
    @State private var sourceImage: UIImage?
    @State private var previewOriginal: UIImage?
    @State private var previewImage: UIImage?
    @State private var thumbnails: [NativeIrisFilter: UIImage] = [:]
    @State private var filter: NativeIrisFilter = .original
    @State private var settings = NativeIrisSettings()
    @State private var tab: EditorTab = .filters
    @State private var comparing = false
    @State private var isRendering = false
    @State private var isSaving = false
    @State private var toast: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var thumbnailTask: Task<Void, Never>?

    private enum EditorTab: Hashable {
        case filters
        case adjustments
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()

            if sourceImage == nil {
                emptyState
            } else {
                editorContent
            }

            if let toast {
                Text(toast)
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.74), in: Capsule())
                    .padding(.horizontal, 28)
                    .padding(.top, 10)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle("Iris 原生调色")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if sourceImage != nil {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Text("换图")
                    }
                    .disabled(isSaving)

                    Button {
                        Task { await savePhoto() }
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存").fontWeight(.bold)
                        }
                    }
                    .disabled(sourceImage == nil || isSaving)
                }
            }
        }
        .onChange(of: pickerItem) { _, item in
            Task { await loadImage(from: item) }
        }
        .onChange(of: filter) { _, _ in schedulePreview() }
        .onChange(of: settings) { _, _ in schedulePreview() }
        .task(id: toast) {
            guard toast != nil else { return }
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled { toast = nil }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.34, green: 0.52, blue: 1.0),
                                Color(red: 0.67, green: 0.36, blue: 0.92)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 92, height: 92)
                    .shadow(color: Color.purple.opacity(0.28), radius: 22, y: 12)

                Image(systemName: "paintpalette.fill")
                    .font(.system(size: 39, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(spacing: 7) {
                Text("原生调色工作台")
                    .font(.title3.weight(.bold))
                Text("选一张照片，使用滤镜、曝光、对比、饱和、色温和锐度调节，完成后直接保存到相册。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 330)
            }

            PhotosPicker(selection: $pickerItem, matching: .images) {
                Label("选择照片", systemImage: "photo.on.rectangle")
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 13)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(30)
    }

    private var editorContent: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ZStack {
                    Color.black

                    if let displayImage = comparing ? previewOriginal : previewImage {
                        Image(uiImage: displayImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }

                    if isRendering {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                            .padding(16)
                            .background(.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 16))
                    }

                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Text(comparing ? "原图" : "按住画面对比")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(.black.opacity(0.52), in: Capsule())
                                .padding(14)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !comparing { comparing = true }
                        }
                        .onEnded { _ in comparing = false }
                )
            }
            .background(Color.black)

            controlPanel
        }
    }

    private var controlPanel: some View {
        VStack(spacing: 12) {
            Picker("编辑分类", selection: $tab) {
                Text("滤镜").tag(EditorTab.filters)
                Text("调节").tag(EditorTab.adjustments)
            }
            .pickerStyle(.segmented)

            switch tab {
            case .filters:
                filterStrip
            case .adjustments:
                adjustmentPanel
            }

            Button {
                Task { await savePhoto() }
            } label: {
                HStack(spacing: 8) {
                    if isSaving {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "square.and.arrow.down")
                    }
                    Text(isSaving ? "正在保存…" : "保存到相册")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 48)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isSaving || sourceImage == nil)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(.ultraThinMaterial)
    }

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 13) {
                ForEach(NativeIrisFilter.allCases) { item in
                    Button {
                        filter = item
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                if let thumb = thumbnails[item] {
                                    Image(uiImage: thumb)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Rectangle().fill(Color.secondary.opacity(0.18))
                                }
                            }
                            .frame(width: 58, height: 58)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(
                                        filter == item ? Color.accentColor : Color.white.opacity(0.12),
                                        lineWidth: filter == item ? 3 : 1
                                    )
                            }

                            Text(item.title)
                                .font(.caption2.weight(filter == item ? .bold : .medium))
                                .foregroundStyle(filter == item ? Color.accentColor : .secondary)
                        }
                        .frame(width: 64)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: 82)
    }

    private var adjustmentPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                IrisSliderRow(title: "曝光", value: $settings.exposure, range: -1...1, text: formatSigned(settings.exposure))
                IrisSliderRow(title: "亮度", value: $settings.brightness, range: -0.18...0.18, text: formatSigned(settings.brightness))
                IrisSliderRow(title: "对比", value: $settings.contrast, range: 0.75...1.45, text: String(format: "%.2f", settings.contrast))
                IrisSliderRow(title: "饱和", value: $settings.saturation, range: 0...2, text: String(format: "%.2f", settings.saturation))
                IrisSliderRow(title: "色温", value: $settings.warmth, range: -1...1, text: settings.warmth == 0 ? "0" : (settings.warmth > 0 ? "暖 \(Int(settings.warmth * 100))" : "冷 \(Int(abs(settings.warmth) * 100))"))
                IrisSliderRow(title: "色调", value: $settings.tint, range: -1...1, text: settings.tint == 0 ? "0" : (settings.tint > 0 ? "品红 \(Int(settings.tint * 100))" : "绿 \(Int(abs(settings.tint) * 100))"))
                IrisSliderRow(title: "高光抑制", value: $settings.highlights, range: 0...1, text: "\(Int(settings.highlights * 100))")
                IrisSliderRow(title: "阴影提亮", value: $settings.shadows, range: 0...1, text: "\(Int(settings.shadows * 100))")
                IrisSliderRow(title: "锐度", value: $settings.sharpness, range: 0...1.2, text: String(format: "%.2f", settings.sharpness))
                IrisSliderRow(title: "暗角", value: $settings.vignette, range: 0...1, text: "\(Int(settings.vignette * 100))")
                IrisSliderRow(title: "颗粒", value: $settings.grain, range: 0...1, text: "\(Int(settings.grain * 100))")

                Button(role: .none) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        settings = .neutral
                        filter = .original
                    }
                } label: {
                    Label("重置滤镜和调节", systemImage: "arrow.counterclockwise")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                }
                .buttonStyle(.bordered)
            }
            .padding(.vertical, 2)
        }
        .frame(height: 168)
    }

    private func formatSigned(_ value: Double) -> String {
        if abs(value) < 0.005 { return "0" }
        return String(format: "%+.2f", value)
    }

    @MainActor
    private func loadImage(from item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data)?.normalizedUp() else {
                toast = "无法读取这张图片"
                return
            }

            previewTask?.cancel()
            thumbnailTask?.cancel()
            thumbnails = [:]
            settings = .neutral
            filter = .original
            comparing = false
            sourceImage = image

            let originalPreview = await Task.detached(priority: .userInitiated) {
                NativeIrisRenderer.render(
                    image,
                    maxDimension: 1500,
                    filter: .original,
                    settings: .neutral
                )
            }.value

            previewOriginal = originalPreview
            previewImage = originalPreview
            generateThumbnails(for: image)
        } catch {
            toast = "读取图片失败：\(error.localizedDescription)"
        }
    }

    private func generateThumbnails(for image: UIImage) {
        thumbnailTask?.cancel()
        thumbnailTask = Task.detached(priority: .utility) {
            var result: [NativeIrisFilter: UIImage] = [:]
            for item in NativeIrisFilter.allCases {
                if Task.isCancelled { return }
                if let thumb = NativeIrisRenderer.render(
                    image,
                    maxDimension: 150,
                    filter: item,
                    settings: .neutral
                ) {
                    result[item] = thumb
                }
            }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                thumbnails = result
            }
        }
    }

    private func schedulePreview() {
        guard let source = sourceImage else { return }
        previewTask?.cancel()
        isRendering = true

        let selectedFilter = filter
        let currentSettings = settings

        previewTask = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(90))
            if Task.isCancelled { return }
            let image = NativeIrisRenderer.render(
                source,
                maxDimension: 1500,
                filter: selectedFilter,
                settings: currentSettings
            )
            await MainActor.run {
                if Task.isCancelled { return }
                previewImage = image
                isRendering = false
            }
        }
    }

    @MainActor
    private func savePhoto() async {
        guard let source = sourceImage else { return }
        isSaving = true
        defer { isSaving = false }

        let selectedFilter = filter
        let currentSettings = settings

        let jpegData = await Task.detached(priority: .userInitiated) {
            NativeIrisRenderer.jpegData(
                source,
                filter: selectedFilter,
                settings: currentSettings,
                compressionQuality: 0.95
            )
        }.value

        guard let jpegData else {
            toast = "图片处理失败，请换一张试试"
            return
        }

        do {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                let url = try writeTemporaryFile(jpegData)
                toast = "没有相册权限，已打开系统分享"
                IrisSystemPresenter.share([url])
                return
            }

            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "Iris-Native-\(Int(Date().timeIntervalSince1970)).jpg"
                request.addResource(with: .photo, data: jpegData, options: options)
            }

            toast = "已保存到相册"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            do {
                let url = try writeTemporaryFile(jpegData)
                toast = "保存相册失败，已打开系统分享"
                IrisSystemPresenter.share([url])
            } catch {
                toast = "保存失败：\(error.localizedDescription)"
            }
        }
    }

    private func writeTemporaryFile(_ data: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent("Iris-Native-\(Int(Date().timeIntervalSince1970)).jpg")
        try data.write(to: url, options: .atomic)
        return url
    }
}

private struct IrisSliderRow: View {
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

enum NativeIrisFilter: String, CaseIterable, Identifiable {
    case original
    case fresh
    case warm
    case cool
    case mono
    case noir
    case fade
    case chrome
    case sepia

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

struct NativeIrisSettings: Equatable {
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

    static let neutral = NativeIrisSettings()
}

enum NativeIrisRenderer {
    private static let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .cacheIntermediates: false
    ])

    static func jpegData(
        _ image: UIImage,
        filter: NativeIrisFilter,
        settings: NativeIrisSettings,
        compressionQuality: CGFloat
    ) -> Data? {
        guard let output = makeOutput(image, maxDimension: nil, filter: filter, settings: settings),
              let cgImage = context.createCGImage(output, from: output.extent) else {
            return nil
        }
        let rendered = UIImage(cgImage: cgImage, scale: 1, orientation: .up)
        return rendered.jpegData(compressionQuality: compressionQuality)
    }

    static func render(
        _ image: UIImage,
        maxDimension: CGFloat?,
        filter: NativeIrisFilter,
        settings: NativeIrisSettings
    ) -> UIImage? {
        guard let output = makeOutput(
            image,
            maxDimension: maxDimension,
            filter: filter,
            settings: settings
        ),
        let cgImage = context.createCGImage(output, from: output.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    private static func makeOutput(
        _ image: UIImage,
        maxDimension: CGFloat?,
        filter: NativeIrisFilter,
        settings: NativeIrisSettings
    ) -> CIImage? {
        let initialImage = CIImage(image: image) ?? image.cgImage.map { CIImage(cgImage: $0) }
        guard var ciImage = initialImage else {
            return nil
        }

        if let maxDimension {
            let longest = max(ciImage.extent.width, ciImage.extent.height)
            if longest > maxDimension {
                let scale = maxDimension / longest
                ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
        }

        ciImage = applyPreset(filter, to: ciImage)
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

    private static func applyPreset(_ filter: NativeIrisFilter, to image: CIImage) -> CIImage {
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

private extension UIImage {
    func normalizedUp() -> UIImage {
        guard imageOrientation != .up else { return self }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
