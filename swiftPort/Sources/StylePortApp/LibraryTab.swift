import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Every photo the app may see: the whole library with full access, or the person's
/// selection with limited access.
struct LibraryTab: View {
    @Environment(\.portQueue) private var queue
    @AppStorage(AppSettings.librarySortKey) private var sort = LibrarySort.captured
    @AppStorage(AppSettings.libraryAscendingKey) private var ascending = true
    @AppStorage(AppSettings.styleFilterKey) private var styleFilter = StyleFilter.all
    @AppStorage(AppSettings.anyImageKey) private var anyImage = false
    @StateObject private var model = AssetListModel(
        scope: .library,
        sort: LibrarySort(rawValue: UserDefaults.standard.string(forKey: AppSettings.librarySortKey) ?? "")
            ?? .captured,
        ascending: UserDefaults.standard.bool(forKey: AppSettings.libraryAscendingKey)
    )
    @State private var status = PhotoLibraryService.status
    @State private var importingFiles = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Library")
                // Large title in the button row, as in Photos, instead of a band of its own.
                .toolbarTitleDisplayMode(.inlineLarge)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if status == .authorized || status == .limited {
                            SortMenu()
                        }
                        Menu {
                            if status == .limited {
                                Button {
                                    LimitedLibrary.presentPicker()
                                } label: {
                                    Label("Select More Photos…", systemImage: "photo.badge.plus")
                                }
                            }
                            Button {
                                importingFiles = true
                            } label: {
                                Label(anyImage ? L("Import Images…") : L("Import HEIC (and MOV) Files…"), systemImage: "folder")
                            }
                        } label: {
                            Label("Add", systemImage: "plus")
                        }
                    }
                }
                .fileImporter(
                    isPresented: $importingFiles,
                    allowedContentTypes: anyImage ? [.image, .quickTimeMovie] : [.heic, .heif, .quickTimeMovie],
                    allowsMultipleSelection: true
                ) { result in
                    if case .success(let urls) = result { queue?.port(files: urls) }
                }
        }
        .task {
            status = await PhotoLibraryService.requestAccess()
            if status == .authorized || status == .limited { model.load() }
        }
        .onChange(of: scenePhase) { _, phase in
            // Access can change in Settings while the app is in the background.
            guard phase == .active else { return }
            let now = PhotoLibraryService.status
            if now != status {
                status = now
                if now == .authorized || now == .limited { model.load() }
            }
        }
        .onChange(of: sort) { _, sort in model.setSort(sort, ascending: ascending) }
        .onChange(of: ascending) { _, ascending in model.setSort(sort, ascending: ascending) }
        .onChange(of: styleFilter) { _, _ in model.reload() }
    }

    @ViewBuilder
    private var content: some View {
        switch status {
        case .authorized, .limited:
            AssetGridView(model: model) {
                if status == .limited {
                    ContentUnavailableView {
                        Label("No Photos Selected", systemImage: "photo.badge.plus")
                    } description: {
                        Text("Palettify only sees the photos you choose. Select the photos you want to style.")
                    } actions: {
                        Button("Select Photos…") { LimitedLibrary.presentPicker() }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    ContentUnavailableView(
                        "No Photos",
                        systemImage: "photo",
                        description: Text("Photos you take or save appear here.")
                    )
                }
            }
        case .notDetermined:
            ProgressView()
        default:
            ContentUnavailableView {
                Label("No Access to Photos", systemImage: "lock")
            } description: {
                Text("Palettify reads each original HEIC and its Live Photo video, and saves the styled result. Allow access in Settings.")
            } actions: {
                Button("Open Settings") { LimitedLibrary.openSettings() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// A focused three-step flow for people who do not want to learn the full photo library grid.
struct QuickStartTab: View {
    @EnvironmentObject private var queue: PortQueue
    @AppStorage(AppSettings.anyImageKey) private var anyImage = false
    @Environment(\.scenePhase) private var scenePhase

    @State private var status = PhotoLibraryService.status
    @State private var showPicker = false
    @State private var batchIDs = Set<UUID>()
    @State private var message: String?
    @State private var showToolbox = false
    @State private var showIris = false
    @State private var showCamera = false

    private var jobs: [PortJob] {
        queue.jobs.filter { batchIDs.contains($0.id) }
    }

    private var successCount: Int {
        jobs.reduce(into: 0) { count, job in
            if case .done = job.phase { count += 1 }
        }
    }

    private var failedCount: Int {
        jobs.filter(\.isFailed).count
    }

    private var finished: Bool {
        !jobs.isEmpty && jobs.allSatisfy(\.isFinished)
    }

    private var currentTitle: String? {
        jobs.first(where: { !$0.isFinished })?.title
    }

    private var warnings: [String] {
        jobs.flatMap(\.warnings)
    }

    private var failures: [String] {
        jobs.compactMap { job -> String? in
            guard case .failed(let reason) = job.phase else { return nil }
            return reason
        }
    }

    private var primaryTitle: String {
        if queue.isRunning && !jobs.isEmpty { return "正在生成…" }
        switch status {
        case .authorized, .limited: return "选择照片并生成"
        case .notDetermined: return "允许访问照片"
        default: return "去设置允许照片访问"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    actionCard
                    if !jobs.isEmpty { progressCard }
                    stepsCard
                    footerNote
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("一键调色盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showCamera = true
                    } label: {
                        Label("相机", systemImage: "camera.fill")
                    }
                    .accessibilityHint("拍照并自动写入摄影风格")
                }
            }
        }
        .sheet(isPresented: $showPicker) {
            QuickPhotoPicker { assets, pickerMessage in
                if let pickerMessage { message = pickerMessage }
                guard !assets.isEmpty else { return }
                batchIDs = Set(queue.port(assets))
            }
        }
        .sheet(isPresented: $showToolbox) {
            PhotoToolboxView()
        }
        .fullScreenCover(isPresented: $showIris) {
            NavigationStack {
                NativeIrisEditorView()
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            NativeCameraView()
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
        .task {
            status = await PhotoLibraryService.requestAccess()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { status = PhotoLibraryService.status }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("旧照片也能用原生调色盘")
                .font(.title2.bold())
            Text("选择相册里的 HEIC 原图，生成带摄影风格数据的新照片。调色和保存仍由苹果照片编辑器完成，不是仿制面板。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
    }

    private var actionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                showCamera = true
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.99, green: 0.58, blue: 0.26),
                                        Color(red: 0.88, green: 0.28, blue: 0.34)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 42, height: 42)
                        Image(systemName: "camera.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("相机")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                        Text("实况 · 比例 · 曝光 · 滤镜，拍完自动写入摄影风格")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.24, green: 0.16, blue: 0.33),
                                    Color(red: 0.10, green: 0.07, blue: 0.17)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .stroke(.white.opacity(0.09), lineWidth: 1)
                }
            }
            .buttonStyle(.plain)

            Button(action: primaryAction) {
                HStack {
                    Spacer()
                    Label(primaryTitle, systemImage: "wand.and.stars")
                        .font(.headline)
                    Spacer()
                }
                .padding(.vertical, 6)
            }
            .modernProminentButton()
            .disabled(queue.isRunning)

            Text("默认另存为新照片，不会覆盖原图。实况照片会尽量一起处理；若视频部分无法移植，会回退为静态照片并说明原因。")
                .font(.caption)
                .foregroundStyle(.secondary)

            DisclosureGroup("兼容选项") {
                Toggle("处理 JPEG / PNG / 截图（实验）", isOn: $anyImage)
                    .onChange(of: anyImage) { _, _ in AppSettings.mirrorToShared() }
                    .font(.subheadline)
            }
            .font(.subheadline.weight(.medium))

            Divider()

            Button {
                showToolbox = true
            } label: {
                HStack {
                    Label("格式转换 / 压缩工具箱", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

            Divider()

            Button {
                showIris = true
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.43, green: 0.55, blue: 1.0),
                                        Color(red: 0.62, green: 0.39, blue: 0.95)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 42, height: 42)
                        Image(systemName: "paintpalette.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Iris 调色盘完整版")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                        Text("原生滤镜、精细调节、对比与高清导出")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.66))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.15, green: 0.19, blue: 0.32),
                                    Color(red: 0.075, green: 0.09, blue: 0.16)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .stroke(.white.opacity(0.09), lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
        }
        .quickCard()
    }

    @ViewBuilder
    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !finished {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在处理 \(min(successCount + failedCount + 1, jobs.count))/\(jobs.count)")
                        .font(.headline)
                }
                if let currentTitle {
                    Text(currentTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                ProgressView(
                    value: Double(successCount + failedCount),
                    total: Double(max(jobs.count, 1))
                )
            } else if failedCount == 0 {
                Label("已生成 \(successCount) 张新照片", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)

                Text("打开系统“照片”，找到最新的带 “_PhotographicStyle” 后缀的照片，点“编辑”，再进入摄影风格/调色盘。")
                    .font(.subheadline)

                HStack {
                    Button {
                        openPhotosApp()
                    } label: {
                        Label("打开照片", systemImage: "photo")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        batchIDs = []
                        showPicker = true
                    } label: {
                        Label("继续处理", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                Label("\(successCount) 张完成，\(failedCount) 张失败", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)

                if let firstFailure = failures.first {
                    Text(firstFailure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    batchIDs = []
                    showPicker = true
                } label: {
                    Label("重新选择", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
            }

            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .quickCard()
    }

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("只需三步")
                .font(.headline)
            QuickStep(
                number: 1,
                title: "选择旧照片",
                detail: "优先选择 iPhone 11–15 拍摄的 HEIC 原图，避免使用聊天软件压缩后的版本。"
            )
            QuickStep(
                number: 2,
                title: "等待生成新照片",
                detail: "保留原图，生成带风格数据的副本；批量处理时可以停留在本页查看进度。"
            )
            QuickStep(
                number: 3,
                title: "在系统照片里调色",
                detail: "打开新照片 → 编辑 → 摄影风格/调色盘；iOS 27 还会显示质感与颗粒控制。"
            )
        }
        .quickCard()
    }

    private var footerNote: some View {
        Text("如果调色盘没有出现，请确认手机运行 iOS 26 或更新系统、打开的是新生成的副本而不是原图。质感/颗粒需要 iOS 27；JPEG、截图和他人拍摄的照片属于实验转换。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    private func primaryAction() {
        switch status {
        case .authorized, .limited:
            showPicker = true
        case .notDetermined:
            Task {
                status = await PhotoLibraryService.requestAccess()
                if status == .authorized || status == .limited {
                    showPicker = true
                }
            }
        default:
            LimitedLibrary.openSettings()
        }
    }

    private func openPhotosApp() {
        guard let url = URL(string: "photos-redirect://") else { return }
        UIApplication.shared.open(url)
    }
}

private struct QuickStep: View {
    let number: Int
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(.blue))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct QuickCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        if #available(iOS 26.0, *) {
            content
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: shape)
        } else {
            content
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
        }
    }
}

private extension View {
    func quickCard() -> some View {
        modifier(QuickCardModifier())
    }
}

/// System photo picker. It runs out-of-process and resolves selected items back to PHAssets
/// so the existing original-resource and Live Photo pipeline can be reused.
struct QuickPhotoPicker: UIViewControllerRepresentable {
    let onFinish: ([PHAsset], String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onFinish: ([PHAsset], String?) -> Void

        init(onFinish: @escaping ([PHAsset], String?) -> Void) {
            self.onFinish = onFinish
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)

            guard !results.isEmpty else {
                onFinish([], nil)
                return
            }

            let identifiers = results.compactMap(\.assetIdentifier)
            guard !identifiers.isEmpty else {
                onFinish([], "系统选择器没有返回照片标识符。请确认已允许 App 访问照片，或改用“导入文件”方式。")
                return
            }

            let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            var assetsByIdentifier: [String: PHAsset] = [:]
            fetchResult.enumerateObjects { asset, _, _ in
                assetsByIdentifier[asset.localIdentifier] = asset
            }

            let assets = identifiers.compactMap { assetsByIdentifier[$0] }
            if assets.isEmpty {
                onFinish([], "所选照片无法从相册读取。请检查照片是否仍在本机，或先下载 iCloud 原图后重试。")
            } else if assets.count < identifiers.count {
                onFinish(assets, "有 \(identifiers.count - assets.count) 张照片无法读取，将只处理可访问的照片。")
            } else {
                onFinish(assets, nil)
            }
        }
    }
}
