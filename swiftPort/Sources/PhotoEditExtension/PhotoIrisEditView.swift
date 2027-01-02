import SwiftUI
import UIKit

/// 照片编辑扩展的可观察状态。控制器在 startContentEditing 时灌入原图与历史配方，
/// 系统点击“完成”时控制器直接读取 state 做全分辨率渲染。
@MainActor
final class PEEditorModel: ObservableObject {
    @Published var sourceImage: UIImage?
    @Published var state: PEIrisState = .initial
    @Published var previewImage: UIImage?
    @Published var originalImage: UIImage?
    @Published var thumbnails: [PEIrisFilter: UIImage] = [:]
    @Published var comparing = false
    @Published var isRendering = false

    private var previewTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var configured = false

    func configure(image: UIImage, initial: PEIrisState) {
        guard !configured else { return }
        configured = true
        sourceImage = image
        state = initial

        originalImage = PEIrisRenderer.render(image, maxDimension: 1500, state: .neutralRender)
        previewImage = PEIrisRenderer.render(image, maxDimension: 1500, state: initial)
        generateThumbnails(for: image)
        schedulePreview()
    }

    func applyPad() {
        var settings = state.settings
        state.padMode.apply(
            x: state.padX,
            y: state.padY,
            intensity: state.padIntensity,
            to: &settings
        )
        state.settings = settings
    }

    func resetAll() {
        state.filter = .original
        state.settings = .neutral
        state.padX = 0
        state.padY = 0
        state.padIntensity = 1
        state.padTouched = false
    }

    func schedulePreview() {
        guard let source = sourceImage else { return }
        previewTask?.cancel()
        isRendering = true

        let currentState = state
        previewTask = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(90))
            if Task.isCancelled { return }
            let image = PEIrisRenderer.render(source, maxDimension: 1500, state: currentState)
            await MainActor.run {
                if Task.isCancelled { return }
                self.previewImage = image
                self.isRendering = false
            }
        }
    }

    private func generateThumbnails(for image: UIImage) {
        thumbnailTask?.cancel()
        thumbnailTask = Task.detached(priority: .utility) {
            var result: [PEIrisFilter: UIImage] = [:]
            for filter in PEIrisFilter.allCases {
                if Task.isCancelled { return }
                var thumbState = PEIrisState.neutralRender
                thumbState.filter = filter
                if let thumb = PEIrisRenderer.render(image, maxDimension: 150, state: thumbState) {
                    result[filter] = thumb
                }
            }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.thumbnails = result
            }
        }
    }
}

struct PhotoIrisEditView: View {
    @ObservedObject var model: PEEditorModel

    private enum Tab: Hashable {
        case palette, filters, adjustments
    }
    @State private var tab: Tab = .palette

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.sourceImage == nil {
                ProgressView().controlSize(.large).tint(.white)
            } else {
                content
            }
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ZStack {
                    Color.black

                    if let display = model.comparing ? model.originalImage : model.previewImage {
                        Image(uiImage: display)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }

                    if model.isRendering {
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
                            Text(model.comparing ? "原图" : "按住画面对比")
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
                            if !model.comparing { model.comparing = true }
                        }
                        .onEnded { _ in model.comparing = false }
                )
            }
            .background(Color.black)

            controlPanel
        }
    }

    private var controlPanel: some View {
        VStack(spacing: 12) {
            Picker("编辑分类", selection: $tab) {
                Text("调色盘").tag(Tab.palette)
                Text("滤镜").tag(Tab.filters)
                Text("调节").tag(Tab.adjustments)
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

            Text("调整后点右上角「完成」写回相册，可随时还原")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .background(.ultraThinMaterial)
        .onChange(of: model.state.filter) { _, _ in model.schedulePreview() }
        .onChange(of: model.state.settings) { _, _ in model.schedulePreview() }
        .onChange(of: model.state.padX) { _, _ in
            model.state.padTouched = true
            model.applyPad()
        }
        .onChange(of: model.state.padY) { _, _ in
            model.state.padTouched = true
            model.applyPad()
        }
        .onChange(of: model.state.padIntensity) { _, _ in
            guard model.state.padTouched else { return }
            model.applyPad()
        }
        .onChange(of: model.state.padMode) { _, _ in
            guard model.state.padTouched else { return }
            model.applyPad()
        }
    }

    private var palettePanel: some View {
        VStack(spacing: 9) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PEIrisPadMode.allCases) { mode in
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                model.state.padMode = mode
                            }
                        } label: {
                            Text(mode.title)
                                .font(.caption2.weight(model.state.padMode == mode ? .bold : .semibold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(
                                    model.state.padMode == mode ? Color.accentColor : Color.secondary.opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(model.state.padMode == mode ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 1)
            }

            HStack(alignment: .center, spacing: 14) {
                PEIrisColorPad(
                    x: $model.state.padX,
                    y: $model.state.padY,
                    colors: model.state.padMode.surfaceColors,
                    labels: model.state.padMode.cornerLabels
                )
                .frame(width: 148, height: 148)

                VStack(alignment: .leading, spacing: 7) {
                    Text(model.state.padMode.title)
                        .font(.subheadline.weight(.bold))
                    Text(model.state.padMode.detail)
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
                        Text("\(Int(model.state.padIntensity * 100))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $model.state.padIntensity, in: 0...1)
                        .tint(.accentColor)

                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { model.resetAll() }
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
                ForEach(PEIrisFilter.allCases) { item in
                    Button {
                        model.state.filter = item
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                if let thumb = model.thumbnails[item] {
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
                                        model.state.filter == item ? Color.accentColor : Color.white.opacity(0.12),
                                        lineWidth: model.state.filter == item ? 3 : 1
                                    )
                            }

                            Text(item.title)
                                .font(.caption2.weight(model.state.filter == item ? .bold : .medium))
                                .foregroundStyle(model.state.filter == item ? Color.accentColor : .secondary)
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
                PEIrisSliderRow(title: "曝光", value: $model.state.settings.exposure, range: -1...1, text: formatSigned(model.state.settings.exposure))
                PEIrisSliderRow(title: "亮度", value: $model.state.settings.brightness, range: -0.18...0.18, text: formatSigned(model.state.settings.brightness))
                PEIrisSliderRow(title: "对比", value: $model.state.settings.contrast, range: 0.75...1.45, text: String(format: "%.2f", model.state.settings.contrast))
                PEIrisSliderRow(title: "饱和", value: $model.state.settings.saturation, range: 0...2, text: String(format: "%.2f", model.state.settings.saturation))
                PEIrisSliderRow(title: "色温", value: $model.state.settings.warmth, range: -1...1, text: warmthText(model.state.settings.warmth))
                PEIrisSliderRow(title: "色调", value: $model.state.settings.tint, range: -1...1, text: tintText(model.state.settings.tint))
                PEIrisSliderRow(title: "高光抑制", value: $model.state.settings.highlights, range: 0...1, text: "\(Int(model.state.settings.highlights * 100))")
                PEIrisSliderRow(title: "阴影提亮", value: $model.state.settings.shadows, range: 0...1, text: "\(Int(model.state.settings.shadows * 100))")
                PEIrisSliderRow(title: "锐度", value: $model.state.settings.sharpness, range: 0...1.2, text: String(format: "%.2f", model.state.settings.sharpness))
                PEIrisSliderRow(title: "暗角", value: $model.state.settings.vignette, range: 0...1, text: "\(Int(model.state.settings.vignette * 100))")
                PEIrisSliderRow(title: "颗粒", value: $model.state.settings.grain, range: 0...1, text: "\(Int(model.state.settings.grain * 100))")

                Button {
                    withAnimation(.easeOut(duration: 0.15)) { model.resetAll() }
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

    private func warmthText(_ value: Double) -> String {
        if value == 0 { return "0" }
        return value > 0 ? "暖 \(Int(value * 100))" : "冷 \(Int(abs(value) * 100))"
    }

    private func tintText(_ value: Double) -> String {
        if value == 0 { return "0" }
        return value > 0 ? "品红 \(Int(value * 100))" : "绿 \(Int(abs(value) * 100))"
    }
}
