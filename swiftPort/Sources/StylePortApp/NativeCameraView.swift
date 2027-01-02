import AVFoundation
import ImageIO
import Photos
import StylePortCore
import SwiftUI
import UIKit

/// A native AVFoundation camera inside Palettify. Every shot is captured straight to HEIC,
/// gets Apple's Photographic Style metadata written into the file while it is still in
/// memory, and is saved to the photo library as a finished styled photo: the result opens in
/// Photos with the native style controls already available, without a separate conversion.
final class NativeCameraModel: NSObject, ObservableObject {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.nathanhanapps.styleport.nativecamera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var currentPosition: AVCaptureDevice.Position = .back
    private var configured = false

    @Published private(set) var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var isRunning = false
    @Published private(set) var isProcessing = false
    @Published private(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published private(set) var hasFlash = false
    @Published var flashMode: AVCaptureDevice.FlashMode = .auto
    @Published private(set) var statusText: String?
    @Published private(set) var errorText: String?
    @Published private(set) var lastThumbnail: UIImage?

    // MARK: Lifecycle

    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        DispatchQueue.main.async { [weak self] in self?.authorization = status }
        switch status {
        case .authorized:
            configureIfNeeded()
            setRunning(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.authorization = granted ? .authorized : .denied
                    if granted {
                        self.configureIfNeeded()
                        self.setRunning(true)
                    }
                }
            }
        default:
            break
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    private func setRunning(_ running: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if running {
                if !self.session.isRunning { self.session.startRunning() }
            } else if self.session.isRunning {
                self.session.stopRunning()
            }
            let runningNow = self.session.isRunning
            DispatchQueue.main.async { self.isRunning = runningNow }
        }
    }

    private func configureIfNeeded() {
        sessionQueue.async { [weak self] in
            guard let self, !self.configured else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo
            var flashAvailable = false
            if let device = Self.device(for: .back),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
                flashAvailable = device.hasFlash
            }
            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
                self.photoOutput.maxPhotoQualityPrioritization = .quality
                self.limitPhotoDimensions()
            }
            self.session.commitConfiguration()
            self.configured = true
            DispatchQueue.main.async {
                self.hasFlash = flashAvailable
                self.cameraPosition = .back
            }
        }
    }

    /// 12 MP captures: the size Apple's Photographic Style delta maps are fitted for, and the
    /// same grid the Any Image conversion builds. 48 MP frames would only be scaled back down.
    private func limitPhotoDimensions() {
        guard let device = videoInput?.device else { return }
        let dimensions = device.activeFormat.supportedMaxPhotoDimensions
        let candidates = dimensions.filter { Int($0.width) * Int($0.height) <= 12_600_000 }
        if let best = candidates.max(by: {
            Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
        }) {
            photoOutput.maxPhotoDimensions = best
        }
    }

    private static func device(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    // MARK: Controls

    func cycleFlashMode() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch self.flashMode {
            case .auto: self.flashMode = .on
            case .on: self.flashMode = .off
            case .off: self.flashMode = .auto
            @unknown default: self.flashMode = .auto
            }
        }
    }

    func switchCamera() {
        guard !isProcessing else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let target: AVCaptureDevice.Position = self.currentPosition == .back ? .front : .back
            guard let device = Self.device(for: target),
                  let input = try? AVCaptureDeviceInput(device: device) else { return }
            self.session.beginConfiguration()
            if let old = self.videoInput { self.session.removeInput(old) }
            if self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
                self.currentPosition = target
                self.session.commitConfiguration()
                let flashAvailable = device.hasFlash
                DispatchQueue.main.async {
                    self.cameraPosition = target
                    self.hasFlash = flashAvailable
                    if !flashAvailable { self.flashMode = .off }
                }
            } else {
                if let old = self.videoInput { self.session.addInput(old) }
                self.session.commitConfiguration()
            }
        }
    }

    func capturePhoto() {
        guard !isProcessing else { return }
        DispatchQueue.main.async { [weak self] in
            self?.isProcessing = true
            self?.statusText = "正在拍摄…"
            self?.errorText = nil
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.session.isRunning, let device = self.videoInput?.device else {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.statusText = nil
                    self.errorText = "相机还没有准备好。"
                }
                return
            }
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            }
            settings.photoQualityPrioritization = .quality
            settings.flashMode = device.hasFlash ? self.flashMode : .off
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    // MARK: Stylising and saving

    private func stylizeAndSave(_ data: Data) {
        DispatchQueue.main.async { [weak self] in
            self?.isProcessing = true
            self?.statusText = "正在注入原生摄影风格…"
            self?.errorText = nil
        }
        let capturedAt = Date()
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let styled = try NativeCameraModel.stylize(data, capturedAt: capturedAt)
                let saved = try await NativeCameraModel.save(
                    styled.data,
                    filename: NativeCameraModel.filename(at: capturedAt, styled: true)
                )
                guard !saved.isEmpty else { throw StylePortError.invalidData("Photos returned no identifier.") }
                let thumbnail = NativeCameraModel.thumbnail(from: styled.data)
                let detail = styled.report.addedTexture ? "已保存 · 摄影风格 + 质感颗粒" : "已保存 · 自带原生摄影风格"
                await MainActor.run {
                    guard let self else { return }
                    self.isProcessing = false
                    self.lastThumbnail = thumbnail
                    self.statusText = detail
                    self.errorText = nil
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            } catch {
                let message = error.localizedDescription
                // Never drop the shot: save the plain capture so it is still in the library.
                let fallback = try? await NativeCameraModel.save(
                    data,
                    filename: NativeCameraModel.filename(at: capturedAt, styled: false)
                )
                let thumbnail = NativeCameraModel.thumbnail(from: data)
                await MainActor.run {
                    guard let self else { return }
                    self.isProcessing = false
                    self.lastThumbnail = thumbnail
                    if fallback != nil {
                        self.statusText = "已保存原片 · 摄影风格注入失败"
                        self.errorText = message
                    } else {
                        self.statusText = nil
                        self.errorText = "保存失败：\(message)"
                    }
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
            }
        }
    }

    /// Take the camera's HEIC to a styled HEIC. The camera file is an SDR HEIC that the direct
    /// porter doesn't take as it is, so it goes through the same Any Image conversion the app
    /// already uses for JPEG and screenshots, then gets the Photographic Style grafted on.
    private static func stylize(
        _ data: Data,
        capturedAt: Date
    ) throws -> (data: Data, report: StylePortReport) {
        let converted = try RasterImport.convertedForPort(
            data,
            captureDate: capturedAt,
            allowSDR: true
        )
        var options = AppSettings.portOptions
        options.sdr = true
        options.converted = converted != nil
        options.livePhoto = false
        let result = try StylePorter().patch(converted ?? data, options: options)
        return (result.data, result.report)
    }

    private static func filename(at date: Date, styled: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let base = "IMG_" + formatter.string(from: date)
        return styled ? base + "_PhotographicStyle.HEIC" : base + ".HEIC"
    }

    private static func save(_ data: Data, filename: String) async throws -> String {
        let directory = try TemporaryFiles.newDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
        let output = PortOutput(photoURL: url, photoFilename: filename, video: nil, report: nil)
        return try await PhotoLibraryService().saveNew([output]).first ?? ""
    }

    private static func thumbnail(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image)
    }
}

extension NativeCameraModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error {
            DispatchQueue.main.async { [weak self] in
                self?.isProcessing = false
                self?.statusText = nil
                self?.errorText = "拍摄失败：\(error.localizedDescription)"
            }
            return
        }
        guard let data = photo.fileDataRepresentation(), !data.isEmpty else {
            DispatchQueue.main.async { [weak self] in
                self?.isProcessing = false
                self?.statusText = nil
                self?.errorText = "相机没有返回照片数据。"
            }
            return
        }
        stylizeAndSave(data)
    }
}

// MARK: - Camera UI

/// Full-screen native camera: preview, flash, front/back switch and shutter. Each shot is
/// styled automatically before it is saved, so the newest photo in Photos is ready to edit.
struct NativeCameraView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = NativeCameraModel()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.authorization == .authorized {
                CameraPreviewView(session: model.session)
                    .ignoresSafeArea()
            } else {
                permissionPlaceholder
            }

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                statusOverlay
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                bottomBar
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private var flashSymbol: String {
        model.flashMode == .off ? "bolt.slash.fill" : "bolt.fill"
    }

    private var flashLabel: String {
        switch model.flashMode {
        case .auto: return "自动"
        case .on: return "开"
        case .off: return "关"
        @unknown default: return "自动"
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(.black.opacity(0.38), in: Circle())
            }
            .accessibilityLabel("关闭")

            Spacer()

            VStack(spacing: 2) {
                Text("原生相机")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("拍完自动写入苹果摄影风格")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.72))
            }

            Spacer()

            Button {
                model.cycleFlashMode()
            } label: {
                VStack(spacing: 1) {
                    Image(systemName: flashSymbol)
                        .font(.system(size: 14, weight: .semibold))
                    Text(flashLabel)
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(width: 42, height: 42)
                .background(.black.opacity(0.38), in: Circle())
            }
            .opacity(model.hasFlash ? 1 : 0.35)
            .disabled(!model.hasFlash)
            .accessibilityLabel("闪光灯")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var statusOverlay: some View {
        if model.isProcessing {
            HStack(spacing: 8) {
                ProgressView()
                    .tint(.white)
                Text(model.statusText ?? "正在处理…")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.black.opacity(0.58), in: Capsule())
        } else if let error = model.errorText {
            VStack(spacing: 6) {
                if let status = model.statusText {
                    Text(status)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                }
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.yellow)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.92))
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else if let status = model.statusText {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(status)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.black.opacity(0.58), in: Capsule())
        }
    }

    private var bottomBar: some View {
        HStack {
            Button {
                openPhotosApp()
            } label: {
                Group {
                    if let thumbnail = model.lastThumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "photo")
                            .font(.system(size: 18))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(.white.opacity(0.35), lineWidth: 1)
                }
            }
            .disabled(model.lastThumbnail == nil)
            .accessibilityLabel("在照片中查看")

            Spacer()

            Button {
                model.capturePhoto()
            } label: {
                ZStack {
                    Circle()
                        .stroke(.white.opacity(0.9), lineWidth: 4)
                        .frame(width: 76, height: 76)
                    Circle()
                        .fill(.white)
                        .frame(width: 62, height: 62)
                    if model.isProcessing {
                        ProgressView()
                            .tint(.black)
                    }
                }
            }
            .disabled(model.isProcessing || !model.isRunning)
            .opacity(model.isRunning ? 1 : 0.55)
            .accessibilityLabel("拍照")

            Spacer()

            Button {
                model.switchCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(.black.opacity(0.38), in: Circle())
            }
            .disabled(model.isProcessing)
            .accessibilityLabel("切换前后置摄像头")
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 22)
    }

    @ViewBuilder
    private var permissionPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 34))
                .foregroundStyle(.white.opacity(0.8))
            switch model.authorization {
            case .notDetermined:
                ProgressView()
                    .tint(.white)
                Text("正在请求相机权限…")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            case .denied, .restricted:
                Text("需要相机权限")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("请允许 Palettify 使用相机，才能用原生相机拍摄并写入摄影风格。")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button("去设置开启相机") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            case .authorized:
                EmptyView()
            @unknown default:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private func openPhotosApp() {
        guard let url = URL(string: "photos-redirect://") else { return }
        UIApplication.shared.open(url)
    }
}

private struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        let previewLayer = AVCaptureVideoPreviewLayer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            previewLayer.videoGravity = .resizeAspectFill
            layer.addSublayer(previewLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            previewLayer.frame = bounds
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
