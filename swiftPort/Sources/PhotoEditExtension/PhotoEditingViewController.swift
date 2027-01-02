import CoreImage
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UIKit

/// 系统相册“编辑”菜单中的 Palettify 照片编辑扩展入口。
///
/// 编辑结果以渲染后的图像写入 PHContentEditingOutput，同时把 Iris 面板状态作为
/// PHAdjustmentData 保存：系统相册保留“还原”，再次进入本扩展时可还原全部滑块。
/// 这是公开的 Photo Editing Extension 链路；第三方无法把自有面板替换进苹果自带的
/// 摄影风格圆盘。
final class PhotoEditingViewController: UIViewController, PHContentEditingController {
    static let adjustmentFormatIdentifier = "com.david1a21.palettify.iris-edit"
    static let adjustmentFormatVersion = "1.0"

    private let model = PEEditorModel()
    private var contentInput: PHContentEditingInput?
    private var fullResolutionImage: CIImage?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let editor = PhotoIrisEditView(model: model)
        let host = UIHostingController(rootView: editor)
        host.view.backgroundColor = .black
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    // MARK: - PHContentEditingController

    func canHandle(_ adjustmentData: PHAdjustmentData?) -> Bool {
        // 从未编辑过的照片也允许首次进入。
        guard let adjustmentData else { return true }
        return adjustmentData.formatIdentifier == Self.adjustmentFormatIdentifier
    }

    func startContentEditing(
        with contentEditingInput: PHContentEditingInput,
        placeholderImage: UIImage
    ) {
        contentInput = contentEditingInput

        var initialState = PEIrisState.initial
        if let adjustment = contentEditingInput.adjustmentData,
           adjustment.formatIdentifier == Self.adjustmentFormatIdentifier,
           let restored = try? JSONDecoder().decode(PEIrisState.self, from: adjustment.data) {
            initialState = restored
        }

        if let fullURL = contentEditingInput.fullSizeImageURL,
           let fullImage = CIImage(contentsOf: fullURL) {
            let orientation = Self.ciOrientation(
                from: contentEditingInput.fullSizeImageOrientation
            )
            fullResolutionImage = fullImage.oriented(orientation)
        }

        let displayImage = contentEditingInput.displaySizeImage ?? placeholderImage
        DispatchQueue.main.async { [weak self] in
            self?.model.configure(image: displayImage, initial: initialState)
        }
    }

    func cancelContentEditing() {
        fullResolutionImage = nil
    }

    var shouldShowCancelConfirmation: Bool { false }

    func finishContentEditing(
        completionHandler: @escaping (PHContentEditingOutput?) -> Void
    ) {
        guard let input = contentInput else {
            NSLog("[PalettifyPhotoEdit] missing content editing input")
            completionHandler(nil)
            return
        }

        let state = model.state
        let output = PHContentEditingOutput(contentEditingInput: input)

        let source: CIImage?
        if let fullResolutionImage {
            source = fullResolutionImage
        } else if let display = model.sourceImage {
            source = CIImage(image: display)
        } else {
            source = nil
        }

        guard let source else {
            NSLog("[PalettifyPhotoEdit] no source image for render")
            completionHandler(nil)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                guard let cgImage = PEIrisRenderer.renderFullCGImage(
                    source: source,
                    state: state
                ) else {
                    throw NSError(
                        domain: "PalettifyPhotoEdit",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Core Image render failed"]
                    )
                }

                try PEIrisRenderer.write(cgImage, to: output.renderedContentURL)

                let adjustmentData = try JSONEncoder().encode(state)
                output.adjustmentData = PHAdjustmentData(
                    formatIdentifier: Self.adjustmentFormatIdentifier,
                    formatVersion: Self.adjustmentFormatVersion,
                    data: adjustmentData
                )
                completionHandler(output)
            } catch {
                NSLog("[PalettifyPhotoEdit] finish failed: \(error.localizedDescription)")
                completionHandler(nil)
            }
        }
    }

    // MARK: - Orientation

    private static func ciOrientation(
        from uiOrientation: UIImage.Orientation
    ) -> CGImagePropertyOrientation {
        switch uiOrientation {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}
