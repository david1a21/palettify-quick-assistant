import CoreImage
import ImageIO
import Photos
import PhotosUI
import StylePortCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct NativeIrisEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var pickerItem: PhotosPickerItem?
    @State private var sourceImage: UIImage?
    /// PhotosPicker 给出的原始文件数据，仅用于在导出 HEIC 时携带原 EXIF。
    @State private var sourceData: Data?
    @State private var previewOriginal: UIImage?
    @State private var previewImage: UIImage?
    @State private var thumbnails: [NativeIrisFilter: UIImage] = [:]
    @State private var filter: NativeIrisFilter = .original
    @State private var settings = NativeIrisSettings()
    @State private var tab: EditorTab = .palette
    @State private var padMode: NativeIrisPadMode = .classic
    @State private var padX: Double = 0
    @State private var padY: Double = 0
    @State private var padIntensity: Double = 1
    @State private var padTouched = false
    @State private var comparing = false
    @State private var isRendering = false
    @State private var isSaving = false
    @State private var toast: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var thumbnailTask: Task<Void, Never>?
    /// 默认全分辨率保存；仅在用户手动开启时走实验性的摄影风格注入（约 12MP 兼容结构）。
    @AppStorage("palettify.iris.injectStyleOnSave") private var injectStyleOnSave = false

    private enum EditorTab: Hashable {
        case palette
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
        .onChange(of: padX) { _, _ in
            padTouched = true
            applyPad()
        }
        .onChange(of: padY) { _, _ in
            padTouched = true
            applyPad()
        }
        .onChange(of: padIntensity) { _, _ in
            guard padTouched else { return }
            applyPad()
        }
        .onChange(of: padMode) { _, _ in
            guard padTouched else { return }
            applyPad()
        }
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
                Text("选一张照片，在原生二维调色盘上拖动白点，也可以使用滤镜、精细调节、暗角和颗粒，完成后直接保存到相册。")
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
                Text("调色盘").tag(EditorTab.palette)
                Text("滤镜").tag(EditorTab.filters)
                Text("调节").tag(EditorTab.adjustments)
            }
            .pickerStyle(.segmented)

            switch tab {
            case .palette:
                palettePanel
            case .filters:
                filterStrip
            case .adjustments:
                adjustmentPanel
            }

            VStack(spacing: 3) {
                Toggle(isOn: $injectStyleOnSave) {
                    Text("注入苹果摄影风格（实验）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                if injectStyleOnSave {
                    Text("将转为约 12MP 兼容 HEIC 以尝试让系统相册识别风格调节；关闭则按原图像素全分辨率保存。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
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

    private var palettePanel: some View {
        VStack(spacing: 9) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(NativeIrisPadMode.allCases) { mode in
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                padMode = mode
                            }
                        } label: {
                            Text(mode.title)
                                .font(.caption2.weight(padMode == mode ? .bold : .semibold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(
                                    padMode == mode ? Color.accentColor : Color.secondary.opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(padMode == mode ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 1)
            }

            HStack(alignment: .center, spacing: 14) {
                IrisColorPad(
                    x: $padX,
                    y: $padY,
                    colors: padMode.surfaceColors,
                    labels: padMode.cornerLabels
                )
                .frame(width: 148, height: 148)

                VStack(alignment: .leading, spacing: 7) {
                    Text(padMode.title)
                        .font(.subheadline.weight(.bold))
                    Text(padMode.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 2)

                    HStack {
                        Text("强度")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(padIntensity * 100))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $padIntensity, in: 0...1)
                        .tint(.accentColor)

                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            resetAll()
                        }
                    } label: {
                        Label("归零", systemImage: "arrow.counterclockwise")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 196)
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
                        resetAll()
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

    private func resetAll() {
        settings = .neutral
        filter = .original
        padX = 0
        padY = 0
        padIntensity = 1
        padTouched = false
    }

    private func applyPad() {
        var next = settings
        padMode.apply(x: padX, y: padY, intensity: padIntensity, to: &next)
        settings = next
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
            resetAll()
            comparing = false
            sourceImage = image
            sourceData = data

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
        let originalData = sourceData
        let analyzePhoto = AppSettings.analyzePhoto
        let addTexture = AppSettings.texture
        let detectPeople = AppSettings.detectPeople
        let injectStyle = injectStyleOnSave

        let encoded = await Task.detached(priority: .userInitiated) {
            IrisHEICExporter.export(
                source,
                filter: selectedFilter,
                settings: currentSettings,
                originalData: originalData,
                analyzePhoto: analyzePhoto,
                addTexture: addTexture,
                detectPeople: detectPeople,
                injectStyle: injectStyle
            )
        }.value

        guard let encoded else {
            toast = "图片处理失败，请换一张试试"
            return
        }

        do {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                let url = try writeTemporaryFile(encoded.data, fileExtension: encoded.fileExtension)
                toast = "没有相册权限，已打开系统分享"
                IrisSystemPresenter.share([url])
                return
            }

            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                let stamp = Int(Date().timeIntervalSince1970)
                options.originalFilename = "Iris-\(stamp).\(encoded.fileExtension.uppercased())"
                options.uniformTypeIdentifier = encoded.typeIdentifier
                request.addResource(with: .photo, data: encoded.data, options: options)
            }

            toast = encoded.userMessage
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            do {
                let url = try writeTemporaryFile(encoded.data, fileExtension: encoded.fileExtension)
                toast = "保存相册失败，已打开系统分享"
                IrisSystemPresenter.share([url])
            } catch {
                toast = "保存失败：\(error.localizedDescription)"
            }
        }
    }

    private func writeTemporaryFile(_ data: Data, fileExtension: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent(
            "Iris-\(Int(Date().timeIntervalSince1970)).\(fileExtension)"
        )
        try data.write(to: url, options: .atomic)
        return url
    }
}

/// Iris 调色结果 → 带苹果摄影风格数据的 HEIC。
///
/// 调色是像素级重渲染，原 HEIC 的 HDR gain map / 分块结构与新像素不再匹配，因此统一先经
/// `RasterImport` 构造标准 iPhone 形态 HEIC（约 12MP 上限、内嵌缩略图与 Apple Exif），再以
/// converted/SDR 实验路径调用 `StylePorter` 写入摄影风格数据，使系统相册有机会将其识别为
/// 可调节的风格照片。注入失败时回退为普通 HEIC，再回退 JPEG，保证调色结果始终能导出。
enum IrisHEICExporter {
    struct Output {
        let data: Data
        let fileExtension: String
        let typeIdentifier: String
        let injected: Bool
        let userMessage: String
    }

    static func export(
        _ image: UIImage,
        filter: NativeIrisFilter,
        settings: NativeIrisSettings,
        originalData: Data?,
        analyzePhoto: Bool,
        addTexture: Bool,
        detectPeople: Bool,
        injectStyle: Bool
    ) -> Output? {
        guard let cgImage = NativeIrisRenderer.render(
            image,
            maxDimension: nil,
            filter: filter,
            settings: settings
        )?.cgImage else {
            return nil
        }

        if injectStyle {
            return exportInjected(
                cgImage: cgImage,
                originalData: originalData,
                analyzePhoto: analyzePhoto,
                addTexture: addTexture,
                detectPeople: detectPeople,
                image: image,
                filter: filter,
                settings: settings
            )
        }
        return exportFullResolution(cgImage, image: image, filter: filter, settings: settings)
    }

    /// 默认路径：系统 HEIC 编码器按原图像素输出，不经过风格注入用的分块缩放网格；
    /// 设备无法编码 HEIC 时回退全分辨率 JPEG。
    private static func exportFullResolution(
        _ cgImage: CGImage,
        image: UIImage,
        filter: NativeIrisFilter,
        settings: NativeIrisSettings
    ) -> Output? {
        if let heic = encode(cgImage, typeIdentifier: UTType.heic.identifier as CFString, quality: 0.95) {
            return Output(
                data: heic,
                fileExtension: "heic",
                typeIdentifier: UTType.heic.identifier,
                injected: false,
                userMessage: "已保存全分辨率 HEIC"
            )
        }
        if let jpeg = NativeIrisRenderer.jpegData(
            image, filter: filter, settings: settings, compressionQuality: 0.95
        ) {
            return Output(
                data: jpeg,
                fileExtension: "jpg",
                typeIdentifier: UTType.jpeg.identifier,
                injected: false,
                userMessage: "已保存全分辨率 JPEG"
            )
        }
        return nil
    }

    /// 实验路径：先转成约 12MP 的 iPhone 形态 HEIC（RasterImport 的分块/缩略图/Exif 结构是
    /// StylePorter 移植风格 item 的前提），再写入摄影风格数据。任一步失败都回退到普通编码，
    /// 保证调色结果不会丢。
    private static func exportInjected(
        cgImage: CGImage,
        originalData: Data?,
        analyzePhoto: Bool,
        addTexture: Bool,
        detectPeople: Bool,
        image: UIImage,
        filter: NativeIrisFilter,
        settings: NativeIrisSettings
    ) -> Output? {
        do {
            // source 只用于抽取原始 EXIF（相机/日期/位置），像素以调色后的 cgImage 为准。
            let baseHEIC = try RasterImport.heic(
                from: cgImage,
                captureDate: nil,
                source: originalData
            )

            let options = StylePortOptions(
                analyzePhoto: analyzePhoto,
                texture: addTexture,
                sdr: true,
                converted: true,
                detectPeople: detectPeople
            )

            do {
                let result = try StylePorter().patch(baseHEIC, options: options)
                let message = result.report.addedTexture
                    ? "已注入摄影风格 HEIC（含纹理，约 12MP）"
                    : "已注入摄影风格 HEIC（约 12MP）"
                return Output(
                    data: result.data,
                    fileExtension: "heic",
                    typeIdentifier: UTType.heic.identifier,
                    injected: true,
                    userMessage: message
                )
            } catch {
                // 风格注入未成功：至少把调色后的标准 HEIC 保存下来，并明确提示。
                return Output(
                    data: baseHEIC,
                    fileExtension: "heic",
                    typeIdentifier: UTType.heic.identifier,
                    injected: false,
                    userMessage: "风格注入未成功，已保存调色 HEIC"
                )
            }
        } catch {
            // 转换层不可用（含本机 HEIC 编码失败）时，回退全分辨率普通编码。
            return exportFullResolution(cgImage, image: image, filter: filter, settings: settings)
        }
    }

    private static func encode(
        _ cgImage: CGImage,
        typeIdentifier: CFString,
        quality: CGFloat
    ) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, typeIdentifier, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, [
            kCGImageDestinationLossyCompressionQuality: quality
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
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

private struct IrisColorPad: View {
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
                    .fill(
                        LinearGradient(
                            colors: colors,
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )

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

                Circle()
                    .stroke(Color.white.opacity(0.22), lineWidth: 1)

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
                    .overlay {
                        Circle().stroke(Color.black.opacity(0.16), lineWidth: 1)
                    }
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

enum NativeIrisPadMode: String, CaseIterable, Identifiable {
    case classic
    case vivid
    case natural
    case cinema
    case mono
    case cream
    case noir
    case sunset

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

    func apply(x rawX: Double, y rawY: Double, intensity: Double, to settings: inout NativeIrisSettings) {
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
