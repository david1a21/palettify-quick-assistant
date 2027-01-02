import AVFoundation
import CoreImage
import ImageIO
import Photos
import QuartzCore
import StylePortCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Capture options

/// The shape of the saved picture. The camera preview always shows the portrait frame; the
/// captured photo is cropped to the middle of the sensor frame, what is inside the preview.
enum CaptureAspect: String, CaseIterable, Identifiable {
    case ratio4x3, square, ratio16x9

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ratio4x3: return "4:3"
        case .square: return "1:1"
        case .ratio16x9: return "16:9"
        }
    }

    /// Width / height of the upright portrait picture.
    var portraitRatio: CGFloat {
        switch self {
        case .ratio4x3: return 3.0 / 4.0
        case .square: return 1
        case .ratio16x9: return 9.0 / 16.0
        }
    }
}

/// Look applied to the pixels in the viewfinder and baked into the photo. Apple's own camera
/// style picker is private, so these are ours; the saved file still gets the native
/// Photographic Style metadata, so Photos opens it with the apple style controls as usual.
enum CameraLook: String, CaseIterable, Identifiable {
    case original, vivid, warm, cool, mono, vintage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "原片"
        case .vivid: return "鲜明"
        case .warm: return "暖调"
        case .cool: return "冷调"
        case .mono: return "黑白"
        case .vintage: return "复古"
        }
    }

    func apply(to image: CIImage) -> CIImage {
        switch self {
        case .original:
            return image
        case .vivid:
            let controls = Self.filter("CIColorControls", input: image, parameters: [
                kCIInputSaturationKey: 1.28,
                kCIInputContrastKey: 1.08
            ])
            return Self.filter("CIExposureAdjust", input: controls, parameters: [kCIInputEVKey: 0.06])
        case .warm:
            return Self.filter("CITemperatureAndTint", input: image, parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 7600, y: 0)
            ])
        case .cool:
            return Self.filter("CITemperatureAndTint", input: image, parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 5400, y: 0)
            ])
        case .mono:
            return Self.filter("CIPhotoEffectNoir", input: image, parameters: [:])
        case .vintage:
            return Self.filter("CIPhotoEffectInstant", input: image, parameters: [:])
        }
    }

    private static func filter(_ name: String, input: CIImage, parameters: [String: Any]) -> CIImage {
        guard let effect = CIFilter(name: name) else { return input }
        effect.setValue(input, forKey: kCIInputImageKey)
        for (key, value) in parameters {
            effect.setValue(value, forKey: key)
        }
        return effect.outputImage ?? input
    }
}

// MARK: - Viewfinder renderer

/// Draws the camera feed into a UIImageView with the chosen look applied, so the viewfinder
/// shows the filtered picture before the shutter is pressed.
final class CameraPreviewRenderer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    weak var previewView: UIImageView?
    var look: CameraLook = .original

    private let context = CIContext()
    private var lastRender: CFTimeInterval = 0

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        guard now - lastRender >= 1.0 / 30.0 else { return }
        lastRender = now

        var image = CIImage(cvPixelBuffer: buffer)
        if image.extent.width > image.extent.height {
            image = image.oriented(forExifOrientation: Int32(CGImagePropertyOrientation.right.rawValue))
        }
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return }
        let scale = min(1, 900 / max(extent.width, extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let filtered = look.apply(to: scaled).cropped(to: scaled.extent)
        guard let cgImage = context.createCGImage(filtered, from: scaled.extent) else { return }
        let rendered = UIImage(cgImage: cgImage, scale: 2, orientation: .up)
        DispatchQueue.main.async { [weak self] in
            self?.previewView?.image = rendered
        }
    }
}

// MARK: - Camera model

/// A camera built on AVFoundation. Shots are captured as HEIC (Live Photos as a HEIC + MOV
/// pair), cropped to the chosen ratio, given the chosen look, and get Apple's Photographic
/// Style metadata written into the file before being saved to the photo library.
final class NativeCameraModel: NSObject, ObservableObject {
    let session = AVCaptureSession()
    let renderer = CameraPreviewRenderer()

    private let sessionQueue = DispatchQueue(label: "com.nathanhanapps.styleport.nativecamera.session")
    private let videoQueue = DispatchQueue(label: "com.nathanhanapps.styleport.nativecamera.preview")
    private let photoOutput = AVCapturePhotoOutput()
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var currentPosition: AVCaptureDevice.Position = .back
    private var configured = false

    /// A Live Photo capture in progress: both the still and the movie arrive separately.
    private struct PendingLive {
        let timestamp: Date
        let directory: URL
        var stillData: Data?
        var movieURL: URL?
    }
    private var pendingLive: PendingLive?

    @Published private(set) var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var isRunning = false
    @Published private(set) var isProcessing = false
    @Published private(set) var cameraPosition: AVCaptureDevice.Position = .back
    @Published private(set) var hasFlash = false
    @Published var flashMode: AVCaptureDevice.FlashMode = .auto
    @Published private(set) var statusText: String?
    @Published private(set) var errorText: String?
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var aspect: CaptureAspect = .ratio4x3
    @Published private(set) var look: CameraLook = .original
    @Published private(set) var livePhotoSupported = false
    @Published private(set) var livePhotoEnabled = false
    @Published private(set) var exposureBias: Float = 0
    @Published private(set) var exposureRange: ClosedRange<Float> = -2...2

    var previewView: UIImageView? {
        get { renderer.previewView }
        set { renderer.previewView = newValue }
    }


    func clearTransientStatus() {
        statusText = nil
        errorText = nil
    }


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
            var liveSupported = false
            var range: ClosedRange<Float> = -2...2
            if let device = Self.device(for: .back),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
                flashAvailable = device.hasFlash
                let low = max(device.minExposureTargetBias, -2)
                let high = min(device.maxExposureTargetBias, 2)
                if low < high { range = low...high }
            }
            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
                self.photoOutput.maxPhotoQualityPrioritization = .quality
                self.limitPhotoDimensions()
                if self.photoOutput.isLivePhotoCaptureSupported {
                    self.setOutputLivePhotoEnabled(false)
                    liveSupported = true
                }
            }
            if self.session.canAddOutput(self.videoDataOutput) {
                self.videoDataOutput.alwaysDiscardsLateVideoFrames = true
                self.videoDataOutput.setSampleBufferDelegate(self.renderer, queue: self.videoQueue)
                self.session.addOutput(self.videoDataOutput)
                self.orientPreview()
            }
            self.session.commitConfiguration()
            self.configured = true
            DispatchQueue.main.async {
                self.hasFlash = flashAvailable
                self.cameraPosition = .back
                self.livePhotoSupported = liveSupported
                self.exposureRange = range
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

    /// The preview buffers upright in portrait, and never mirrored: the view mirrors the front
    /// camera itself, so the saved selfie keeps the side the sensor saw, as the system camera does.
    private func orientPreview() {
        guard let connection = videoDataOutput.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
    }

    private static func device(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    /// Tap-to-focus and tap-to-meter. imagePoint is normalized (0...1) in the upright,
    /// unmirrored portrait preview image.
    func focusAndExpose(atImagePoint imagePoint: CGPoint) {
        let u = min(max(imagePoint.x, 0), 1)
        let v = min(max(imagePoint.y, 0), 1)
        let devicePoint = CGPoint(x: v, y: 1 - u)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                }
                if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                } else if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {
                // Keep existing focus/exposure settings when configuration cannot be locked.
            }
        }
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

    func select(aspect: CaptureAspect) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.aspect != aspect else { return }
            self.aspect = aspect
            // A single Live Photo frame is the sensor's 4:3; cropping the movie as well is a
            // different edit, so choosing another shape turns Live Photos off.
            if aspect != .ratio4x3 { self.setLivePhotoUIEnabled(false) }
        }
    }

    func select(look: CameraLook) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.look != look else { return }
            self.look = look
            self.renderer.look = look
            // The look is baked into the still's pixels; the Live Photo movie has no look, so
            // choosing one turns Live Photos off to keep the pair consistent.
            if look != .original { self.setLivePhotoUIEnabled(false) }
        }
    }

    func toggleLivePhoto() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.livePhotoSupported else { return }
            self.setLivePhotoUIEnabled(!self.livePhotoEnabled)
            if self.livePhotoEnabled {
                self.look = .original
                self.renderer.look = .original
                self.aspect = .ratio4x3
            }
        }
    }

    /// Keeps the UI flag and `AVCapturePhotoOutput.isLivePhotoCaptureEnabled` in sync. The
    /// output property is only ever read or written on `sessionQueue`.
    private func setLivePhotoUIEnabled(_ enabled: Bool) {
        livePhotoEnabled = enabled
        sessionQueue.async { [weak self] in
            guard let self, self.configured else { return }
            self.setOutputLivePhotoEnabled(enabled)
        }
    }

    /// Must run on `sessionQueue`.
    private func setOutputLivePhotoEnabled(_ enabled: Bool) {
        let supported = photoOutput.isLivePhotoCaptureSupported
        if photoOutput.isLivePhotoCaptureEnabled != (enabled && supported) {
            photoOutput.isLivePhotoCaptureEnabled = enabled && supported
        }
    }

    func setExposureBias(_ value: Float) {
        let range = exposureRange
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        exposureBias = clamped
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {
                // The bias stays at its last value on this device.
            }
        }
    }

    func switchCamera() {
        guard !isProcessing else { return }
        let wantsLive = livePhotoEnabled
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
                // Re-applying per-camera constraints and Live Photo enablement after the
                // configuration change (which can reset isLivePhotoCaptureEnabled to NO).
                self.limitPhotoDimensions()
                self.orientPreview()
                self.setOutputLivePhotoEnabled(wantsLive)
                let liveNow = self.photoOutput.isLivePhotoCaptureEnabled
                let liveSupported = self.photoOutput.isLivePhotoCaptureSupported
                let flashAvailable = device.hasFlash
                self.setBias(0, on: device)
                DispatchQueue.main.async {
                    self.cameraPosition = target
                    self.hasFlash = flashAvailable
                    self.exposureBias = 0
                    self.livePhotoSupported = liveSupported
                    if !liveNow { self.livePhotoEnabled = false }
                    if !flashAvailable { self.flashMode = .off }
                }
            } else {
                if let old = self.videoInput { self.session.addInput(old) }
                self.session.commitConfiguration()
                self.setOutputLivePhotoEnabled(wantsLive)
            }
        }
    }

    private func setBias(_ bias: Float, on device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.setExposureTargetBias(bias, completionHandler: nil)
        device.unlockForConfiguration()
    }

    // MARK: Shutter

    func capturePhoto() {
        guard !isProcessing else { return }
        let timestamp = Date()
        let wantsLive = livePhotoEnabled && livePhotoSupported

        isProcessing = true
        statusText = wantsLive ? "正在拍摄实况…" : "正在拍摄…"
        errorText = nil

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.session.isRunning, let device = self.videoInput?.device else {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.statusText = nil
                    self.errorText = "相机还没有准备好。"
                    self.clearPendingLive()
                }
                return
            }

            // Decide and apply Live Photo state on sessionQueue in the exact same block that
            // calls capturePhoto(with:). AVCapturePhotoSettings throws an Obj-C exception if
            // livePhotoMovieFileURL is non-nil while isLivePhotoCaptureEnabled is NO.
            var useLive = false
            if wantsLive {
                self.setOutputLivePhotoEnabled(true)
                useLive = self.photoOutput.isLivePhotoCaptureEnabled
            } else {
                self.setOutputLivePhotoEnabled(false)
            }

            var directory: URL?
            var movieURL: URL?
            if useLive, let newDirectory = try? TemporaryFiles.newDirectory() {
                let candidate = newDirectory.appendingPathComponent("live.mov")
                // Only attach the movie URL once both output-level flag and URL are final.
                let candidateSettings = self.makePhotoSettings(device: device, movieURL: candidate)
                guard self.photoOutput.isLivePhotoCaptureEnabled else {
                    try? FileManager.default.removeItem(at: newDirectory)
                    DispatchQueue.main.async {
                        self.finishCaptureWithoutLiveOnMain(timestamp: timestamp, reason: "实况暂不可用，已改拍静态照片。")
                    }
                    self.photoOutput.capturePhoto(with: self.makePhotoSettings(device: device, movieURL: nil), delegate: self)
                    return
                }
                directory = newDirectory
                movieURL = candidate
                let settings = candidateSettings
                let pending = PendingLive(timestamp: timestamp, directory: newDirectory)
                DispatchQueue.main.async {
                    self.pendingLive = pending
                }
                self.photoOutput.capturePhoto(with: settings, delegate: self)
                return
            }

            self.setOutputLivePhotoEnabled(false)
            let settings = self.makePhotoSettings(device: device, movieURL: nil)
            DispatchQueue.main.async {
                self.pendingLive = nil
            }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
            if wantsLive {
                let fallbackReason = "实况暂不可用，已改拍静态照片。"
                DispatchQueue.main.async {
                    self.statusText = "正在拍摄…（\(fallbackReason)）"
                }
            }
        }
    }

    /// Called only on sessionQueue.
    private func makePhotoSettings(device: AVCaptureDevice, movieURL: URL?) -> AVCapturePhotoSettings {
        let format: [String: Any] = photoOutput.availablePhotoCodecTypes.contains(.hevc)
            ? [AVVideoCodecKey: AVVideoCodecType.hevc]
            : [AVVideoCodecKey: AVVideoCodecType.jpeg]
        let settings = AVCapturePhotoSettings(format: format)
        // Final safety invariant enforced immediately before capturePhoto is invoked.
        if let movieURL, photoOutput.isLivePhotoCaptureEnabled, photoOutput.isLivePhotoCaptureSupported {
            settings.livePhotoMovieFileURL = movieURL
        }
        settings.photoQualityPrioritization = .quality
        settings.flashMode = device.hasFlash ? flashMode : .off
        return settings
    }

    private func finishCaptureWithoutLiveOnMain(timestamp: Date, reason: String) {
        pendingLive = nil
        statusText = "正在拍摄…"
        errorText = reason
    }

    private func clearPendingLive() {
        guard let pending = pendingLive else { return }
        pendingLive = nil
        try? FileManager.default.removeItem(at: pending.directory)
    }

    private func failLive(_ message: String) {
        clearPendingLive()
        isProcessing = false
        statusText = nil
        errorText = "实况拍摄失败：\(message)"
    }

    private func finishLiveIfReady() {
        guard let pending = pendingLive,
              let still = pending.stillData,
              let movie = pending.movieURL else { return }
        pendingLive = nil
        stylizeAndSave(
            still,
            live: true,
            movieURL: movie,
            capturedAt: pending.timestamp,
            aspect: .ratio4x3,
            look: .original,
            liveDirectory: pending.directory
        )
    }

    // MARK: Stylising and saving

    private func stylizeAndSave(
        _ data: Data,
        live: Bool,
        movieURL: URL?,
        capturedAt: Date,
        aspect: CaptureAspect,
        look: CameraLook,
        liveDirectory: URL?
    ) {
        isProcessing = true
        statusText = live ? "正在写入摄影风格与实况…" : "正在写入摄影风格…"
        errorText = nil

        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                if let liveDirectory { try? FileManager.default.removeItem(at: liveDirectory) }
            }
            do {
                let styled = try NativeCameraModel.processStill(
                    data,
                    capturedAt: capturedAt,
                    aspect: aspect,
                    look: look,
                    livePhoto: live
                )
                let directory = try TemporaryFiles.newDirectory()
                defer { try? FileManager.default.removeItem(at: directory) }
                let photoName = NativeCameraModel.filename(at: capturedAt, styled: true)
                let photoURL = directory.appendingPathComponent(photoName)
                try styled.data.write(to: photoURL, options: .atomic)

                var video: PairedVideo?
                var videoError: String?
                if live, let movieURL {
                    let movieName = (photoName as NSString).deletingPathExtension + ".MOV"
                    let styledURL = directory.appendingPathComponent(movieName)
                    do {
                        try await LivePhotoStyler.style(
                            movieURL,
                            to: styledURL,
                            texture: styled.report.addedTexture
                        )
                        video = PairedVideo(
                            url: styledURL,
                            filename: movieName,
                            typeIdentifier: UTType.quickTimeMovie.identifier
                        )
                    } catch {
                        videoError = error.localizedDescription
                    }
                }

                let output = PortOutput(
                    photoURL: photoURL,
                    photoFilename: photoName,
                    video: video,
                    report: styled.report,
                    videoError: videoError
                )
                let saved = try await PhotoLibraryService().saveNew([output])
                guard !saved.isEmpty else {
                    throw StylePortError.invalidData("Photos returned no identifier.")
                }
                let thumbnail = NativeCameraModel.thumbnail(from: styled.data)
                let detail: String
                if video != nil {
                    detail = styled.report.addedTexture
                        ? "已保存实况 · 摄影风格 + 质感颗粒"
                        : "已保存实况 · 自带原生摄影风格"
                } else if live {
                    detail = "已保存静态照片 · 实况视频处理失败"
                } else {
                    detail = styled.report.addedTexture
                        ? "已保存 · 摄影风格 + 质感颗粒"
                        : "已保存 · 自带原生摄影风格"
                }
                let videoMessage = videoError.map { "实况视频处理失败：\($0)" }
                await MainActor.run {
                    guard let self else { return }
                    self.isProcessing = false
                    self.lastThumbnail = thumbnail
                    self.statusText = detail
                    self.errorText = videoMessage
                    UINotificationFeedbackGenerator().notificationOccurred(
                        videoMessage == nil ? .success : .warning
                    )
                }
            } catch {
                let message = error.localizedDescription
                // Never drop the shot: save the plain capture so it is still in the library.
                let fallback = try? await NativeCameraModel.savePlain(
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

    /// Take the camera's HEIC to a styled HEIC: upright, cropped to the chosen shape, given
    /// the chosen look, converted to an iPhone-shaped HEIC (the same path Any Image uses),
    /// then the Photographic Style is grafted on. `livePhoto` writes the styles schema native
    /// Live Photos carry.
    private static func processStill(
        _ data: Data,
        capturedAt: Date,
        aspect: CaptureAspect,
        look: CameraLook,
        livePhoto: Bool
    ) throws -> (data: Data, report: StylePortReport) {
        let upright = try uprightImage(from: data)
        let prepared = rendered(cropped(upright, to: aspect), look: look)
        let heic = try RasterImport.heic(from: prepared, captureDate: capturedAt, source: data)
        var options = AppSettings.portOptions
        options.sdr = true
        options.converted = true
        options.livePhoto = livePhoto
        let result = try StylePorter().patch(heic, options: options)
        return (result.data, result.report)
    }

    private static let styleContext = CIContext()

    private static func uprightImage(from data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw StylePortError.invalidData("相机照片无法解码。")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height, 1)
        ] as CFDictionary) else {
            throw StylePortError.invalidData("相机照片无法解码。")
        }
        return image
    }

    private static func cropped(_ image: CGImage, to aspect: CaptureAspect) -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0 else { return image }
        let portrait = width <= height
        let target = portrait ? aspect.portraitRatio : 1 / aspect.portraitRatio
        let current = width / height
        if abs(current - target) < 0.01 { return image }
        var cropWidth = width
        var cropHeight = height
        if current > target {
            cropWidth = (height * target).rounded(.down)
        } else {
            cropHeight = (width / target).rounded(.down)
        }
        let rect = CGRect(
            x: ((width - cropWidth) / 2).rounded(.down),
            y: ((height - cropHeight) / 2).rounded(.down),
            width: cropWidth,
            height: cropHeight
        )
        return image.cropping(to: rect) ?? image
    }

    private static func rendered(_ image: CGImage, look: CameraLook) -> CGImage {
        guard look != .original else { return image }
        let input = CIImage(cgImage: image)
        let output = look.apply(to: input).cropped(to: input.extent)
        return styleContext.createCGImage(output, from: input.extent) ?? image
    }

    private static func filename(at date: Date, styled: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let base = "IMG_" + formatter.string(from: date)
        return styled ? base + "_PhotographicStyle.HEIC" : base + ".HEIC"
    }

    private static func savePlain(_ data: Data, filename: String) async throws -> String {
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
        let data = photo.fileDataRepresentation()
        let message = error?.localizedDescription
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.pendingLive != nil {
                if let message {
                    self.failLive(message)
                    return
                }
                guard let data, !data.isEmpty else {
                    self.failLive("相机没有返回照片数据。")
                    return
                }
                self.pendingLive?.stillData = data
                self.finishLiveIfReady()
            } else {
                if let message {
                    self.isProcessing = false
                    self.statusText = nil
                    self.errorText = "拍摄失败：\(message)"
                    return
                }
                guard let data, !data.isEmpty else {
                    self.isProcessing = false
                    self.statusText = nil
                    self.errorText = "相机没有返回照片数据。"
                    return
                }
                let timestamp = Date()
                self.stylizeAndSave(
                    data,
                    live: false,
                    movieURL: nil,
                    capturedAt: timestamp,
                    aspect: self.aspect,
                    look: self.look,
                    liveDirectory: nil
                )
            }
        }
    }

    /// Canonical Swift spelling of the AVCapturePhotoCaptureDelegate live-photo movie
    /// callback. Because it witnesses the protocol requirement, the compiler exports the
    /// exact ObjC selector AVFoundation preflights:
    /// captureOutput:didFinishProcessingLivePhotoToMovieFileAtURL:duration:photoDisplayTime:resolvedSettings:error:
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingLivePhotoToMovieFileAt fileURL: URL,
        duration: CMTime,
        photoDisplayTime: CMTime,
        resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        handleLivePhotoMovie(fileURL, error: error)
    }

    private func handleLivePhotoMovie(_ fileURL: URL, error: Error?) {
        let message = error?.localizedDescription
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.pendingLive != nil else { return }
            if let message {
                self.failLive(message)
                return
            }
            self.pendingLive?.movieURL = fileURL
            self.finishLiveIfReady()
        }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        let message = error?.localizedDescription
        DispatchQueue.main.async { [weak self] in
            // A pair that finished was already handed on and cleared pendingLive. Still here
            // means a part never arrived: report it instead of leaving the shutter waiting.
            guard let self, let pending = self.pendingLive else { return }
            if message != nil || pending.stillData == nil || pending.movieURL == nil {
                self.failLive(message ?? "实况没有拍摄完整。")
            }
        }
    }
}

// MARK: - Camera UI

/// Full-screen camera: viewfinder with the chosen look, flash, aspect ratio, Live Photos,
/// exposure compensation, front/back switch and shutter. Each shot is styled automatically
/// before it is saved, so the newest photo in Photos is ready to edit.
struct NativeCameraView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = NativeCameraModel()

    var body: some View {
        // GeometryReader's proposal already excludes the status bar and home indicator.
        // Every region has an explicit frame so neither the preview image nor any row can
        // push controls off screen or overlap the Dynamic Island.
        GeometryReader { geo in
            let topHeight: CGFloat = 50
            let controlsHeight: CGFloat = 230
            let slotHeight = max(120, geo.size.height - topHeight - controlsHeight - 16)
            let maxFrameWidth = max(120, geo.size.width - 24)
            let ratio = model.aspect.portraitRatio
            let frameHeight = min(slotHeight, maxFrameWidth / ratio)
            let frameWidth = frameHeight * ratio

            VStack(spacing: 0) {
                topBar
                    .frame(height: topHeight)
                    .padding(.horizontal, 14)

                Color.black
                    .frame(width: frameWidth, height: frameHeight)
                    .overlay {
                        if model.authorization == .authorized {
                            CameraPreviewView(model: model)
                        } else {
                            permissionCard
                        }
                    }
                    .overlay(alignment: .top) {
                        statusBanner
                            .padding(.top, 10)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    }
                    .frame(width: maxFrameWidth, height: slotHeight)

                bottomControls
                    .frame(height: controlsHeight)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black.ignoresSafeArea())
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

    private var exposureBinding: Binding<Float> {
        Binding(
            get: { model.exposureBias },
            set: { model.setExposureBias($0) }
        )
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.16), in: Circle())
            }
            .accessibilityLabel("关闭")

            Spacer(minLength: 0)

            VStack(spacing: 2) {
                Text("相机")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("拍完自动写入苹果摄影风格")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
            }

            Spacer(minLength: 0)

            Button {
                model.cycleFlashMode()
            } label: {
                VStack(spacing: 1) {
                    Image(systemName: flashSymbol)
                        .font(.system(size: 14, weight: .semibold))
                    Text(flashLabel)
                        .font(.system(size: 8))
                }
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color.white.opacity(0.16), in: Circle())
            }
            .opacity(model.hasFlash ? 1 : 0.4)
            .disabled(!model.hasFlash)
            .accessibilityLabel("闪光灯")
        }
    }

    @ViewBuilder
    private var statusBanner: some View {
        if model.isProcessing || model.statusText != nil || model.errorText != nil {
            HStack(spacing: 6) {
                if !model.isProcessing {
                    Image(systemName: model.errorText == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(model.errorText == nil ? Color.green : Color.yellow)
                }
                Text(model.errorText ?? model.statusText ?? "正在处理…")
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !model.isProcessing {
                    Button {
                        model.clearTransientStatus()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.65), in: Capsule())
        }
    }

    @ViewBuilder
    private var permissionCard: some View {
        switch model.authorization {
        case .notDetermined:
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("正在请求相机权限…")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
            }
        case .authorized:
            EmptyView()
        default:
            VStack(spacing: 12) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.75))
                Text("需要相机权限")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Button("去设置开启相机") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.footnote.weight(.semibold))
            }
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 8) {
            lookStrip
                .frame(height: 32)
            ratioAndLiveRow
                .frame(height: 32)
            exposureRow
                .frame(height: 30)
            bottomBar
                .frame(height: 84)
        }
        .padding(.top, 6)
        .padding(.bottom, 6)
        .frame(height: 230)
        .background(Color.black)
    }

    // All six looks in one plain HStack: no horizontal ScrollView to expand or offset.
    private var lookStrip: some View {
        HStack(spacing: 5) {
            ForEach(CameraLook.allCases) { look in
                Button {
                    model.select(look: look)
                } label: {
                    Text(look.title)
                        .font(.caption.weight(model.look == look ? .bold : .medium))
                        .foregroundStyle(model.look == look ? Color.black : Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(
                            Capsule().fill(model.look == look ? Color.white : Color.white.opacity(0.16))
                        )
                }
                .buttonStyle(.plain)
                .disabled(model.livePhotoEnabled)
                .opacity(model.livePhotoEnabled ? 0.4 : 1)
            }
        }
        .padding(.horizontal, 12)
    }

    private var ratioAndLiveRow: some View {
        HStack(spacing: 6) {
            ForEach(CaptureAspect.allCases) { aspect in
                Button {
                    model.select(aspect: aspect)
                } label: {
                    Text(aspect.title)
                        .font(.caption.weight(model.aspect == aspect ? .bold : .medium))
                        .foregroundStyle(model.aspect == aspect ? Color.black : Color.white)
                        .frame(width: 52, height: 30)
                        .background(
                            Capsule().fill(model.aspect == aspect ? Color.white : Color.white.opacity(0.16))
                        )
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)

            Button {
                model.toggleLivePhoto()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "livephoto")
                        .font(.system(size: 12, weight: .bold))
                    Text(model.livePhotoEnabled ? "实况开" : "实况关")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(model.livePhotoEnabled ? Color.black : Color.white)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(
                    Capsule().fill(model.livePhotoEnabled ? Color.yellow : Color.white.opacity(0.16))
                )
            }
            .buttonStyle(.plain)
            .opacity(model.livePhotoSupported ? 1 : 0.4)
            .disabled(!model.livePhotoSupported)
        }
        .padding(.horizontal, 12)
    }

    private var exposureRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.min.fill")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.8))
            Slider(value: exposureBinding, in: model.exposureRange)
                .tint(.white)
            Image(systemName: "sun.max.fill")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.8))
            Text(String(format: "%+.1f EV", model.exposureBias))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 54, alignment: .trailing)
        }
        .padding(.horizontal, 14)
    }

    private var bottomBar: some View {
        HStack {
            Group {
                if let thumbnail = model.lastThumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 18))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.white.opacity(0.12))
                }
            }
            .frame(width: 46, height: 46)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.white.opacity(0.25), lineWidth: 1)
            }
            .onTapGesture {
                openPhotosApp()
            }

            Spacer(minLength: 0)

            Button {
                model.capturePhoto()
            } label: {
                ZStack {
                    Circle()
                        .stroke(.white, lineWidth: 4)
                        .frame(width: 72, height: 72)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 58, height: 58)
                    if model.isProcessing {
                        ProgressView()
                            .tint(.black)
                    }
                }
                .frame(width: 76, height: 76)
            }
            .disabled(model.isProcessing)
            .accessibilityLabel("拍照")

            Spacer(minLength: 0)

            Button {
                model.switchCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(Color.white.opacity(0.16), in: Circle())
            }
            .disabled(model.isProcessing)
            .accessibilityLabel("切换前后置摄像头")
        }
        .padding(.horizontal, 28)
    }

    private func openPhotosApp() {
        guard let url = URL(string: "photos-redirect://") else { return }
        UIApplication.shared.open(url)
    }
}

/// Plain UIView container holding the UIImageView with Auto Layout. Unlike exposing a
/// UIImageView directly to SwiftUI, its intrinsicContentSize never becomes the image's
/// pixel dimensions (which were pushing the whole camera layout off screen).
final class CameraPreviewContainerView: UIView {
    let imageView = UIImageView()
    weak var model: NativeCameraModel?
    private let focusRing = UIView()
    private var hideFocusWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.isUserInteractionEnabled = false
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])

        focusRing.isUserInteractionEnabled = false
        focusRing.layer.borderColor = UIColor.systemYellow.cgColor
        focusRing.layer.borderWidth = 1.8
        focusRing.layer.cornerRadius = 6
        focusRing.bounds = CGRect(x: 0, y: 0, width: 74, height: 74)
        focusRing.isHidden = true
        addSubview(focusRing)

        isUserInteractionEnabled = true
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleFocusTap(_:))))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    @objc private func handleFocusTap(_ gesture: UITapGestureRecognizer) {
        guard imageView.image != nil else { return }
        let location = gesture.location(in: self)
        let inImage = imageView.convert(location, from: self)
        let u = min(max(inImage.x / max(imageView.bounds.width, 1), 0), 1)
        let v = min(max(inImage.y / max(imageView.bounds.height, 1), 0), 1)
        model?.focusAndExpose(atImagePoint: CGPoint(x: u, y: v))
        showFocusIndicator(at: location)
    }

    private func showFocusIndicator(at point: CGPoint) {
        hideFocusWorkItem?.cancel()
        focusRing.center = point
        focusRing.alpha = 1
        focusRing.isHidden = false
        focusRing.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        UIView.animate(withDuration: 0.2) {
            self.focusRing.transform = .identity
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            UIView.animate(withDuration: 0.25, animations: {
                self.focusRing.alpha = 0
            }, completion: { _ in
                self.focusRing.isHidden = true
            })
        }
        hideFocusWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: work)
    }
}

private struct CameraPreviewView: UIViewRepresentable {
    let model: NativeCameraModel

    func makeUIView(context: Context) -> CameraPreviewContainerView {
        let container = CameraPreviewContainerView()
        container.model = model
        model.previewView = container.imageView
        return container
    }

    func updateUIView(_ container: CameraPreviewContainerView, context: Context) {
        container.model = model
        let mirrored = model.cameraPosition == .front
        let isMirrored = container.imageView.transform.a < 0
        if mirrored != isMirrored {
            container.imageView.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
        }
    }
}
