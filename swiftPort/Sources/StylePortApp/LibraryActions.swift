import CoreLocation
import ImageIO
import MapKit
import Photos
import StylePortCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// PhotoKit library operations. None of these delete assets from the library.
enum LibraryActions {
    static func update(_ assets: [PHAsset], _ change: @escaping (PHAssetChangeRequest, PHAsset) -> Void) async throws {
        try await PhotoLibraryService().requireReadWriteAccess()
        try await PHPhotoLibrary.shared().performChanges {
            for asset in assets { change(PHAssetChangeRequest(for: asset), asset) }
        }
    }

    @MainActor
    static func copy(_ assets: [PHAsset]) async throws {
        var items: [[String: Any]] = []
        for asset in assets {
            let resources = PHAssetResource.assetResources(for: asset)
            guard let photo = resources.first(where: { $0.type == .fullSizePhoto })
                    ?? resources.first(where: { $0.type == .photo }) else { throw LibraryError.assetUnavailable }
            items.append([photo.uniformTypeIdentifier: try await PhotoLibraryService.data(for: photo)])
        }
        UIPasteboard.general.setItems(items, options: [.localOnly: true])
    }

    static func duplicate(_ assets: [PHAsset]) async throws {
        try await PhotoLibraryService().requireReadWriteAccess()
        struct Copy {
            let asset: PHAsset
            let photo: URL
            let video: URL?
            let filename: String
        }
        var copies: [Copy] = []
        defer {
            for copy in copies {
                try? FileManager.default.removeItem(at: copy.photo)
                if let video = copy.video { try? FileManager.default.removeItem(at: video) }
            }
        }
        for asset in assets {
            let resources = PHAssetResource.assetResources(for: asset)
            guard let photo = resources.first(where: { $0.type == .fullSizePhoto })
                    ?? resources.first(where: { $0.type == .photo }) else { throw LibraryError.assetUnavailable }
            let paired = resources.first(where: { $0.type == .fullSizePairedVideo })
                ?? resources.first(where: { $0.type == .pairedVideo })
            let file = try await PhotoLibraryService.temporaryCopy(of: photo)
            do {
                let video: URL?
                if let paired { video = try await PhotoLibraryService.temporaryCopy(of: paired) } else { video = nil }
                copies.append(Copy(asset: asset, photo: file, video: video, filename: photo.originalFilename))
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
        let prepared = copies
        try await PHPhotoLibrary.shared().performChanges {
            for copy in prepared {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = copy.filename
                request.addResource(with: .photo, fileURL: copy.photo, options: options)
                if let video = copy.video { request.addResource(with: .pairedVideo, fileURL: video, options: nil) }
                request.creationDate = copy.asset.creationDate
                request.location = copy.asset.location
                request.isFavorite = copy.asset.isFavorite
            }
        }
    }

    static func albums() -> [PHAssetCollection] {
        let fetched = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        return (0..<fetched.count).map { fetched.object(at: $0) }
            .filter { $0.canPerform(.addContent) }
            .sorted { ($0.localizedTitle ?? "").localizedStandardCompare($1.localizedTitle ?? "") == .orderedAscending }
    }

    static func add(_ assets: [PHAsset], to album: PHAssetCollection, movingFrom source: PHAssetCollection?) async throws {
        guard album.canPerform(.addContent), source?.localIdentifier != album.localIdentifier else {
            throw LibraryError.saveFailed(L("Choose a different editable destination album."))
        }
        if let source, !source.canPerform(.removeContent) {
            throw LibraryError.saveFailed(L("The source album can't be changed."))
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.addAssets(assets as NSArray)
            if let source { PHAssetCollectionChangeRequest(for: source)?.removeAssets(assets as NSArray) }
        }
    }
}

struct LibrarySelectionActions: View {
    let assets: [PHAsset]
    let sourceAlbum: PHAssetCollection?
    var changed: () -> Void
    @State private var busy = false
    @State private var hiding = false
    @State private var sheet: Editor?
    @State private var message: String?
    private enum Editor: String, Identifiable {
        case album, move, date, location
        var id: String { rawValue }
    }
    private var allFavorite: Bool { !assets.isEmpty && assets.allSatisfy(\.isFavorite) }
    private var allHidden: Bool { !assets.isEmpty && assets.allSatisfy(\.isHidden) }

    var body: some View {
        Menu {
            Button { run(L("Copied")) { try await LibraryActions.copy(assets) } } label: { Label("Copy", systemImage: "doc.on.doc") }
            Button { run(L("Duplicated")) { try await LibraryActions.duplicate(assets) } } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
            Button {
                let value = !allFavorite
                run(value ? L("Added to Favorites") : L("Removed from Favorites")) {
                    try await LibraryActions.update(assets) { request, _ in request.isFavorite = value }
                }
            } label: { Label(allFavorite ? L("Remove from Favorites") : L("Favorite"), systemImage: allFavorite ? "heart.slash" : "heart") }
            Button { hiding = true } label: { Label(allHidden ? L("Unhide") : L("Hide"), systemImage: allHidden ? "eye" : "eye.slash") }
            Divider()
            Button { sheet = .album } label: { Label("Add to Album…", systemImage: "rectangle.stack.badge.plus") }
            Button { sheet = .move } label: { Label("Move Between Albums…", systemImage: "folder") }
            Divider()
            Button { sheet = .date } label: { Label("Adjust Date & Time…", systemImage: "calendar.badge.clock") }
            Button { sheet = .location } label: { Label("Adjust Location…", systemImage: "mappin.and.ellipse") }
        } label: {
            Group {
                if busy { ProgressView() }
                else { Label("Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly).font(.title2) }
            }
            // A full 44 pt target: the bare symbol was too small to hit.
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .disabled(assets.isEmpty || busy)
        .confirmationDialog(allHidden ? L("Unhide selected photos?") : L("Hide selected photos?"), isPresented: $hiding) {
            Button(allHidden ? L("Unhide") : L("Hide")) {
                let value = !allHidden
                run(value ? L("Hidden") : L("Unhidden")) {
                    try await LibraryActions.update(assets) { request, _ in request.isHidden = value }
                }
            }
        } message: { Text("This changes the selected photos in your library. Hidden photos remain in the Hidden album.") }
        .sheet(item: $sheet) { editor in
            switch editor {
            case .album, .move:
                AlbumActionSheet(assets: assets, moving: editor == .move, initialSource: sourceAlbum, completed: changed)
                    .formSheetSizing()
            case .date: DateActionSheet(assets: assets, completed: changed).formSheetSizing()
            case .location: LocationActionSheet(assets: assets, completed: changed).formSheetSizing()
            }
        }
        .alert("Library", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }

    private func run(_ success: String, action: @escaping () async throws -> Void) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await action(); changed(); message = success }
            catch { message = error.localizedDescription }
        }
    }
}

private struct AlbumActionSheet: View {
    let assets: [PHAsset]
    let moving: Bool
    let initialSource: PHAssetCollection?
    let completed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var albums: [PHAssetCollection] = []
    @State private var source = ""
    @State private var destination = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if moving {
                    Picker("From Album", selection: $source) {
                        Text("Choose an Album").tag("")
                        ForEach(albums.filter { $0.canPerform(.removeContent) }, id: \.localIdentifier) {
                            Text($0.localizedTitle ?? L("Album")).tag($0.localIdentifier)
                        }
                    }
                }
                Picker("To Album", selection: $destination) {
                    Text("Choose an Album").tag("")
                    ForEach(albums, id: \.localIdentifier) { Text($0.localizedTitle ?? L("Album")).tag($0.localIdentifier) }
                }
                Text(moving ? L("Selected photos are added to the destination and removed only from the chosen source album. They stay in your library and other albums.")
                     : L("The selected photos stay in your library and existing albums.")).font(.footnote).foregroundStyle(.secondary)
                if albums.isEmpty { Text("Create an editable album in Photos first.") }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(moving ? L("Move Photos") : L("Add to Album"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(moving ? L("Move") : L("Add")) { save() }
                        .disabled(busy || destination.isEmpty || (moving && (source.isEmpty || source == destination)))
                }
            }
            .interactiveDismissDisabled(busy)
            .task { albums = LibraryActions.albums(); source = initialSource?.localIdentifier ?? "" }
        }
    }

    private func save() {
        guard let target = albums.first(where: { $0.localIdentifier == destination }) else { return }
        let origin = moving ? albums.first(where: { $0.localIdentifier == source }) : nil
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await LibraryActions.add(assets, to: target, movingFrom: origin); completed(); dismiss() }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct DateActionSheet: View {
    let assets: [PHAsset]
    let completed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()
    @State private var preserveIntervals = true
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("New Date & Time", selection: $date)
                if assets.count > 1 { Toggle("Keep Time Differences", isOn: $preserveIntervals) }
                Text(preserveIntervals ? L("The first selected photo moves to this date and time. The same time offset is applied to the others.")
                     : L("All selected photos get this date and time.")).font(.footnote).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Adjust Date & Time")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) { Button("Adjust") { save() }.disabled(busy) }
            }
            .interactiveDismissDisabled(busy)
            .onAppear { date = assets.first?.creationDate ?? Date() }
        }
    }

    private func save() {
        let selected = date
        let delta = selected.timeIntervalSince(assets.first?.creationDate ?? selected)
        let relative = preserveIntervals
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await LibraryActions.update(assets) { request, asset in
                    request.creationDate = relative ? asset.creationDate?.addingTimeInterval(delta) ?? selected : selected
                }
                completed(); dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct LocationActionSheet: View {
    let assets: [PHAsset]
    let completed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var search = ""
    @State private var camera: MapCameraPosition = .automatic
    @State private var busy = false
    @State private var error: String?
    private var coordinate: CLLocationCoordinate2D? {
        guard let lat = Double(latitude), let lon = Double(longitude), lat.isFinite, lon.isFinite,
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Search for a Place", text: $search).submitLabel(.search).onSubmit { findPlace() }
                    MapReader { proxy in
                        Map(position: $camera) {
                            if let coordinate { Marker("Selected Location", coordinate: coordinate) }
                        }
                        .onTapGesture { point in
                            if let coordinate = proxy.convert(point, from: .local) { choose(coordinate) }
                        }
                    }
                    .frame(height: 240)
                    HStack { Text("Latitude"); TextField("-90…90", text: $latitude).multilineTextAlignment(.trailing) }
                    HStack { Text("Longitude"); TextField("-180…180", text: $longitude).multilineTextAlignment(.trailing) }
                } footer: { Text("Tap the map, search for a place, or enter coordinates. This location applies to all selected photos.") }
                Button("Remove Location", role: .destructive) { save(nil) }.disabled(busy)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Adjust Location")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) { Button("Adjust") { save(coordinate) }.disabled(busy || coordinate == nil) }
            }
            .interactiveDismissDisabled(busy)
            .onAppear { if let coordinate = assets.first?.location?.coordinate { choose(coordinate) } }
        }
    }

    private func choose(_ point: CLLocationCoordinate2D) {
        latitude = String(format: "%.6f", point.latitude)
        longitude = String(format: "%.6f", point.longitude)
        camera = .region(MKCoordinateRegion(center: point, span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)))
    }

    private func findPlace() {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let request = MKLocalSearch.Request(); request.naturalLanguageQuery = query
                let response = try await MKLocalSearch(request: request).start()
                guard let item = response.mapItems.first else { error = L("No matching place found."); return }
                choose(item.placemark.coordinate)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func save(_ point: CLLocationCoordinate2D?) {
        busy = true
        let location = point.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        Task { @MainActor in
            defer { busy = false }
            do {
                try await LibraryActions.update(assets) { request, _ in request.location = location }
                completed(); dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Format conversion toolbox

struct PhotoConvertOptions: Sendable {
    enum Format: String, CaseIterable, Identifiable, Hashable, Sendable {
        case jpeg
        case heic
        case png

        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .jpeg: return "JPEG（兼容性最好）"
            case .heic: return "HEIC（体积更小）"
            case .png: return "PNG（无损/透明）"
            }
        }
        var pathExtension: String {
            switch self {
            case .jpeg: return "jpg"
            case .heic: return "heic"
            case .png: return "png"
            }
        }
        var typeIdentifier: String {
            switch self {
            case .jpeg: return UTType.jpeg.identifier
            case .heic: return UTType.heic.identifier
            case .png: return UTType.png.identifier
            }
        }
        var isLossy: Bool { self != .png }
    }

    enum Resize: String, CaseIterable, Identifiable, Hashable, Sendable {
        case original
        case max4096
        case max2048
        case max1280

        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .original: return "原始尺寸"
            case .max4096: return "长边 4096"
            case .max2048: return "长边 2048"
            case .max1280: return "长边 1280"
            }
        }
        var maxPixelSize: Int? {
            switch self {
            case .original: return nil
            case .max4096: return 4096
            case .max2048: return 2048
            case .max1280: return 1280
            }
        }
    }

    struct Watermark: Sendable, Hashable {
        enum Position: String, CaseIterable, Identifiable, Hashable, Sendable {
            case topLeft, topCenter, topRight
            case middleLeft, center, middleRight
            case bottomLeft, bottomCenter, bottomRight

            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .topLeft: return "左上"
                case .topCenter: return "顶部居中"
                case .topRight: return "右上"
                case .middleLeft: return "左侧居中"
                case .center: return "正中间"
                case .middleRight: return "右侧居中"
                case .bottomLeft: return "左下"
                case .bottomCenter: return "底部居中"
                case .bottomRight: return "右下"
                }
            }
        }

        enum Ink: String, CaseIterable, Identifiable, Hashable, Sendable {
            case white, black, blue

            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .white: return "白色"
                case .black: return "黑色"
                case .blue: return "蓝色"
                }
            }

            var red: CGFloat {
                switch self { case .white: return 1; case .black: return 0; case .blue: return 0.22 }
            }
            var green: CGFloat {
                switch self { case .white: return 1; case .black: return 0; case .blue: return 0.55 }
            }
            var blue: CGFloat {
                switch self { case .white: return 1; case .black: return 0; case .blue: return 1 }
            }
        }

        enum TimeSource: String, CaseIterable, Identifiable, Hashable, Sendable {
            case captureDate
            case processingDate

            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .captureDate: return "原片拍摄时间"
                case .processingDate: return "当前处理时间"
                }
            }
        }

        enum DateFormat: String, CaseIterable, Identifiable, Hashable, Sendable {
            case dateTime
            case date
            case time
            case chinese
            case custom

            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .dateTime: return "2026-12-30 18:42"
                case .date: return "2026-12-30"
                case .time: return "18:42"
                case .chinese: return "2026年12月30日 18:42"
                case .custom: return "自定义格式"
                }
            }

            var pattern: String? {
                switch self {
                case .dateTime: return "yyyy-MM-dd HH:mm"
                case .date: return "yyyy-MM-dd"
                case .time: return "HH:mm"
                case .chinese: return "yyyy年MM月dd日 HH:mm"
                case .custom: return nil
                }
            }
        }

        var enabled = false
        var text = ""
        var includeTime = false
        var timeSource: TimeSource = .captureDate
        var dateFormat: DateFormat = .dateTime
        var customDateFormat = "yyyy-MM-dd HH:mm"
        var position: Position = .bottomRight
        /// Font size as a fraction of the output image width.
        var fontSizeRatio: Double = 0.045
        var opacity: Double = 0.86
        var ink: Ink = .white

        func timeText(captureDate: Date?, processingDate: Date) -> String? {
            guard includeTime else { return nil }
            let date = timeSource == .captureDate ? (captureDate ?? processingDate) : processingDate
            let pattern = dateFormat.pattern ?? customDateFormat
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.timeZone = .current
            formatter.dateFormat = pattern.isEmpty ? "yyyy-MM-dd HH:mm" : pattern
            return formatter.string(from: date)
        }

        func displayText(captureDate: Date?, processingDate: Date) -> String? {
            let caption = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let time = timeText(captureDate: captureDate, processingDate: processingDate)
            let lines = [caption, time].compactMap { value -> String? in
                guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return value
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
    }

    var format: Format = .jpeg
    var quality: Double = 0.9
    var resize: Resize = .original
    var watermark = Watermark()
    var stripLocation = false
}

enum PhotoConverter {
    enum ConversionError: LocalizedError {
        case decode
        case encode

        var errorDescription: String? {
            switch self {
            case .decode: return "无法解码这张图片，可能是格式不受支持或 iCloud 原图尚未下载。"
            case .encode: return "转换后的图片编码失败。"
            }
        }
    }

    static func convert(
        _ data: Data,
        options: PhotoConvertOptions,
        captureDate: Date? = nil,
        processingDate: Date = Date()
    ) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw ConversionError.decode
        }

        let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let sourceWidth = (sourceProperties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let sourceHeight = (sourceProperties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let originalMaxEdge = max(sourceWidth, sourceHeight)

        // Always ask ImageIO to apply EXIF orientation. When no resize is requested, use the
        // original long edge so the thumbnail path does not accidentally downsample.
        let maxEdge = options.resize.maxPixelSize ?? (originalMaxEdge > 0 ? originalMaxEdge : 12_000)
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCache: false
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw ConversionError.decode
        }

        if options.watermark.enabled,
           let watermarkText = options.watermark.displayText(
               captureDate: captureDate,
               processingDate: processingDate
           ) {
            image = try renderWatermark(
                watermarkText,
                on: image,
                settings: options.watermark,
                fillOpaqueBackground: options.format != .png
            )
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            options.format.typeIdentifier as CFString,
            1,
            nil
        ) else {
            throw ConversionError.encode
        }

        // The image has already been orientation-transformed. Capture date/location are restored
        // through PhotoKit when the converted copy is saved.
        var properties: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if options.format.isLossy {
            properties[kCGImageDestinationLossyCompressionQuality] = options.quality
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ConversionError.encode }
        return output as Data
    }

    private static func renderWatermark(
        _ text: String,
        on image: CGImage,
        settings: PhotoConvertOptions.Watermark,
        fillOpaqueBackground: Bool
    ) throws -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let imageRect = CGRect(x: 0, y: 0, width: width, height: height)
        let margin = max(width * 0.035, 18)
        let fontSize = max(16, width * CGFloat(settings.fontSizeRatio))

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byTruncatingTail
        paragraphStyle.alignment = .left
        paragraphStyle.lineSpacing = fontSize * 0.16

        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.38)
        shadow.shadowBlurRadius = max(2, fontSize * 0.10)
        shadow.shadowOffset = CGSize(width: 0, height: max(1, fontSize * 0.045))

        let color = UIColor(
            red: settings.ink.red,
            green: settings.ink.green,
            blue: settings.ink.blue,
            alpha: CGFloat(settings.opacity)
        )
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle,
            .shadow: shadow
        ]

        let maxTextWidth = max(1, width - margin * 2)
        let maxTextHeight = fontSize * 4.8
        let measured = text.boundingRect(
            with: CGSize(width: maxTextWidth, height: maxTextHeight),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: attributes,
            context: nil
        ).size
        let textWidth = min(ceil(measured.width), maxTextWidth)
        let textHeight = min(ceil(measured.height), maxTextHeight)

        let x: CGFloat
        let y: CGFloat
        switch settings.position {
        case .topLeft, .middleLeft, .bottomLeft:
            x = margin
        case .topCenter, .center, .bottomCenter:
            x = (width - textWidth) / 2
        case .topRight, .middleRight, .bottomRight:
            x = width - textWidth - margin
        }

        switch settings.position {
        case .topLeft, .topCenter, .topRight:
            y = margin
        case .middleLeft, .center, .middleRight:
            y = (height - textHeight) / 2
        case .bottomLeft, .bottomCenter, .bottomRight:
            y = height - textHeight - margin
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = fillOpaqueBackground
        let renderer = UIGraphicsImageRenderer(size: imageRect.size, format: format)
        let rendered = renderer.image { context in
            if fillOpaqueBackground {
                UIColor.white.setFill()
                context.fill(imageRect)
            }
            UIImage(cgImage: image).draw(in: imageRect)
            text.draw(
                with: CGRect(x: x, y: y, width: textWidth, height: textHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: attributes,
                context: nil
            )
        }
        guard let result = rendered.cgImage else { throw ConversionError.encode }
        return result
    }

    static func outputFilename(
        original: String,
        index: Int,
        format: PhotoConvertOptions.Format,
        watermarked: Bool
    ) -> String {
        let base = (original as NSString).deletingPathExtension
        let cleaned = base.isEmpty ? "Photo" : base
        let suffix = watermarked ? "watermarked" : "converted"
        return String(format: "%03d-%@_%@.%@", index + 1, cleaned, suffix, format.pathExtension)
    }
}

struct PhotoDiagnostic: Identifiable, Sendable {
    enum Tone: Sendable {
        case good, warning, bad, unknown
    }

    let id = UUID()
    let title: String
    let detail: String
    let suggestion: String
    let tone: Tone
}

@MainActor
final class PhotoConvertModel: ObservableObject {
    @Published var options = PhotoConvertOptions()
    @Published private(set) var assets: [PHAsset] = []
    @Published private(set) var isProcessing = false
    @Published private(set) var isDiagnosing = false
    @Published private(set) var completedCount = 0
    @Published private(set) var savedCount = 0
    @Published private(set) var outputURLs: [URL] = []
    @Published private(set) var diagnostics: [PhotoDiagnostic] = []
    @Published var errorMessage: String?

    var totalCount: Int { assets.count }
    var progress: Double {
        totalCount == 0 ? 0 : Double(completedCount) / Double(totalCount)
    }

    func setAssets(_ assets: [PHAsset]) {
        self.assets = assets
        completedCount = 0
        savedCount = 0
        outputURLs = []
        diagnostics = []
        errorMessage = nil
    }

    func diagnose() async {
        guard !assets.isEmpty else {
            errorMessage = "请先选择至少一张照片。"
            return
        }
        guard !isDiagnosing else { return }
        isDiagnosing = true
        defer { isDiagnosing = false }

        let service = PhotoLibraryService()
        var results: [PhotoDiagnostic] = []
        for asset in assets {
            let title = PhotoLibraryService.filename(of: asset)
            let dimensions = "\(asset.pixelWidth)×\(asset.pixelHeight)"
            let live = asset.mediaSubtypes.contains(.photoLive) ? "实况照片" : "静态照片"
            let baseDetail = "\(dimensions) · \(live)"
            let eligibility = await service.eligibility(of: asset)

            let diagnostic: PhotoDiagnostic
            switch eligibility {
            case .port:
                diagnostic = PhotoDiagnostic(
                    title: title,
                    detail: baseDetail,
                    suggestion: "可以生成调色盘副本。优先使用原图，处理时保留实况视频。",
                    tone: .good
                )
            case .addTexture:
                diagnostic = PhotoDiagnostic(
                    title: title,
                    detail: baseDetail,
                    suggestion: "已有摄影风格数据；可在首页开启质感/颗粒后追加 iOS 27 控制。",
                    tone: .good
                )
            case .alreadyStyled:
                diagnostic = PhotoDiagnostic(
                    title: title,
                    detail: baseDetail,
                    suggestion: "系统已识别为完整风格照片，直接在照片编辑器中调整即可。",
                    tone: .good
                )
            case .unsupported:
                diagnostic = PhotoDiagnostic(
                    title: title,
                    detail: baseDetail,
                    suggestion: "当前格式、尺寸或增益图结构不受支持。可在首页兼容选项中开启 JPEG/截图实验转换。",
                    tone: .warning
                )
            case .none:
                diagnostic = PhotoDiagnostic(
                    title: title,
                    detail: baseDetail,
                    suggestion: "暂时读不到本机原图。若照片在 iCloud，请先在系统照片中下载原图后再诊断。",
                    tone: .unknown
                )
            }
            results.append(diagnostic)
        }
        diagnostics = results
    }

    func start() async {
        guard !assets.isEmpty else {
            errorMessage = "请先选择至少一张照片。"
            return
        }
        guard !isProcessing else { return }

        isProcessing = true
        completedCount = 0
        savedCount = 0
        outputURLs = []
        defer { isProcessing = false }

        do {
            let service = PhotoLibraryService()
            try await service.requireReadWriteAccess()
            let directory = try TemporaryFiles.newDirectory()
            let conversionOptions = options
            let processingDate = Date()

            struct PreparedFile {
                let url: URL
                let filename: String
                let asset: PHAsset
            }
            var prepared: [PreparedFile] = []

            for (index, asset) in assets.enumerated() {
                let loaded = try await service.loadPhotoData(asset)
                let sourceData = loaded.data
                let captureDate = asset.creationDate
                let converted = try await Task.detached(priority: .userInitiated) {
                    try PhotoConverter.convert(
                        sourceData,
                        options: conversionOptions,
                        captureDate: captureDate,
                        processingDate: processingDate
                    )
                }.value

                let watermarkSettings = conversionOptions.watermark
                let watermarked = watermarkSettings.enabled
                    && watermarkSettings.displayText(
                        captureDate: captureDate,
                        processingDate: processingDate
                    ) != nil
                let filename = PhotoConverter.outputFilename(
                    original: loaded.filename,
                    index: index,
                    format: conversionOptions.format,
                    watermarked: watermarked
                )
                let url = directory.appendingPathComponent(filename)
                try converted.write(to: url, options: .atomic)
                prepared.append(PreparedFile(url: url, filename: filename, asset: asset))
                completedCount = index + 1
            }

            try await PHPhotoLibrary.shared().performChanges {
                for item in prepared {
                    let request = PHAssetCreationRequest.forAsset()
                    let creationOptions = PHAssetResourceCreationOptions()
                    creationOptions.originalFilename = item.filename
                    creationOptions.uniformTypeIdentifier = conversionOptions.format.typeIdentifier
                    request.addResource(with: .photo, fileURL: item.url, options: creationOptions)
                    request.creationDate = item.asset.creationDate
                    if !conversionOptions.stripLocation {
                        request.location = item.asset.location
                    }
                }
            }

            savedCount = prepared.count
            outputURLs = prepared.map(\.url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct PhotoToolboxView: View {
    @StateObject private var model = PhotoConvertModel()
    @State private var showPicker = false
    @Environment(\.dismiss) private var dismiss

    private func diagnosticColor(_ tone: PhotoDiagnostic.Tone) -> Color {
        switch tone {
        case .good: return .green
        case .warning: return .orange
        case .bad: return .red
        case .unknown: return .secondary
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showPicker = true
                    } label: {
                        Label(model.assets.isEmpty ? "选择照片" : "重新选择照片", systemImage: "photo.on.rectangle")
                    }
                    if !model.assets.isEmpty {
                        Text("已选择 \(model.assets.count) 张，转换结果会另存为新照片。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await model.diagnose() }
                    } label: {
                        HStack {
                            Label("诊断调色盘兼容性", systemImage: "stethoscope")
                            Spacer()
                            if model.isDiagnosing { ProgressView() }
                        }
                    }
                    .disabled(model.assets.isEmpty || model.isDiagnosing)
                }

                if !model.diagnostics.isEmpty {
                    Section("诊断结果") {
                        ForEach(model.diagnostics) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(diagnosticColor(item.tone))
                                        .frame(width: 8, height: 8)
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                }
                                Text(item.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(item.suggestion)
                                    .font(.caption)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section {
                    Picker("格式", selection: $model.options.format) {
                        ForEach(PhotoConvertOptions.Format.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    if model.options.format.isLossy {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("质量 \(Int(model.options.quality * 100))%")
                                .font(.subheadline)
                            Slider(value: $model.options.quality, in: 0.3...1.0, step: 0.01)
                        }
                    }
                    Picker("尺寸", selection: $model.options.resize) {
                        ForEach(PhotoConvertOptions.Resize.allCases) { size in
                            Text(size.displayName).tag(size)
                        }
                    }
                    Toggle("不写入位置信息", isOn: $model.options.stripLocation)
                } header: {
                    Text("输出格式")
                } footer: {
                    Text("缩放、编码和水印均在本机完成；默认保留拍摄时间与位置，开启“不写入位置信息”后不会把原相册位置带到新副本。转换副本不会携带摄影风格 MakerNote，需要调色盘的照片请使用首页“生成风格副本”。")
                }

                Section {
                    Toggle("启用水印（署名 / 时间）", isOn: $model.options.watermark.enabled)
                    if model.options.watermark.enabled {
                        TextField("署名文字，例如 @你的名字", text: $model.options.watermark.text)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Toggle("添加时间水印", isOn: $model.options.watermark.includeTime)
                        if model.options.watermark.includeTime {
                            Picker("时间来源", selection: $model.options.watermark.timeSource) {
                                ForEach(PhotoConvertOptions.Watermark.TimeSource.allCases) { source in
                                    Text(source.displayName).tag(source)
                                }
                            }
                            Picker("时间格式", selection: $model.options.watermark.dateFormat) {
                                ForEach(PhotoConvertOptions.Watermark.DateFormat.allCases) { format in
                                    Text(format.displayName).tag(format)
                                }
                            }
                            if model.options.watermark.dateFormat == .custom {
                                TextField("自定义格式，例如 yyyy/MM/dd HH:mm", text: $model.options.watermark.customDateFormat)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                            if let preview = model.options.watermark.displayText(captureDate: nil, processingDate: Date()) {
                                Text("预览：\(preview.replacingOccurrences(of: "\n", with: " / "))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Picker("位置", selection: $model.options.watermark.position) {
                            ForEach(PhotoConvertOptions.Watermark.Position.allCases) { position in
                                Text(position.displayName).tag(position)
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("字号 \(model.options.watermark.fontSizeRatio * 100, specifier: "%.1f")% 图宽")
                                .font(.subheadline)
                            Slider(value: $model.options.watermark.fontSizeRatio, in: 0.02...0.08, step: 0.005)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("不透明度 \(Int(model.options.watermark.opacity * 100))%")
                                .font(.subheadline)
                            Slider(value: $model.options.watermark.opacity, in: 0.2...1.0, step: 0.01)
                        }

                        Picker("颜色", selection: $model.options.watermark.ink) {
                            ForEach(PhotoConvertOptions.Watermark.Ink.allCases) { ink in
                                Text(ink.displayName).tag(ink)
                            }
                        }
                    }
                } header: {
                    Text("批量水印")
                } footer: {
                    Text("署名和时间会直接绘制到导出的图片中；时间优先读取照片原始拍摄时间，读不到时回退为当前时间。不会修改原始照片。")
                }

                Section {
                    Button {
                        Task { await model.start() }
                    } label: {
                        HStack {
                            Spacer()
                            if model.isProcessing {
                                ProgressView().padding(.trailing, 8)
                                Text("正在转换 \(model.completedCount)/\(model.totalCount)")
                            } else {
                                Label("开始转换并保存", systemImage: "square.and.arrow.down")
                            }
                            Spacer()
                        }
                    }
                    .disabled(model.assets.isEmpty || model.isProcessing)

                    if model.isProcessing {
                        ProgressView(value: model.progress)
                    }
                }

                if model.savedCount > 0 {
                    Section {
                        Label("已保存 \(model.savedCount) 张转换副本", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        if !model.outputURLs.isEmpty {
                            ShareLink(items: model.outputURLs) {
                                Label("分享转换文件", systemImage: "square.and.arrow.up")
                            }
                        }
                        Button {
                            if let url = URL(string: "photos-redirect://") {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("打开照片 App", systemImage: "photo")
                        }
                    }
                }
            }
            .navigationTitle("照片工具箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showPicker) {
                QuickPhotoPicker { assets, message in
                    model.errorMessage = message
                    if !assets.isEmpty { model.setAssets(assets) }
                }
            }
            .alert("转换提示", isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
    }
}
