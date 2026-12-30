import Combine
import CoreLocation
import ImageIO
import MapKit
import Photos
import PhotosUI
import StylePortCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit
import Darwin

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

struct PhotoConvertOptions: Sendable, Codable {
    enum Format: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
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

    enum Resize: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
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

    struct Watermark: Sendable, Hashable, Codable {
        enum Style: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
            case floating
            case cameraPlate

            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .floating: return "浮动署名 / 时间"
                case .cameraPlate: return "相机铭牌边"
                }
            }
        }

        enum Position: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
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

        enum Ink: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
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

        enum TimeSource: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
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

        enum DateFormat: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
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
        var style: Style = .floating
        var logoEnabled = false
        var logoScaleRatio: Double = 0.22
        var showCameraModel = true
        var showExposure = true
        var plateInk: Ink = .white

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

    struct FileNaming: Sendable, Hashable, Codable {
        var pattern = "{index}-{name}_{kind}"
        var startIndex = 1
        var indexPadding = 3

        func filename(
            original: String,
            index: Int,
            kind: String,
            date: Date?,
            format: Format
        ) -> String {
            let rawBase = (original as NSString).deletingPathExtension
            let base = FileNaming.sanitize(rawBase.isEmpty ? "Photo" : rawBase)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let dateText = date.map { formatter.string(from: $0) } ?? "unknown-date"
            let padding = max(1, min(8, indexPadding))
            let indexText = String(format: "%0\(padding)d", startIndex + index)

            var stem = pattern
            if stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stem = "{index}-{name}_{kind}"
            }
            stem = stem.replacingOccurrences(of: "{index}", with: indexText)
            stem = stem.replacingOccurrences(of: "{name}", with: base)
            stem = stem.replacingOccurrences(of: "{kind}", with: kind)
            stem = stem.replacingOccurrences(of: "{date}", with: dateText)
            stem = FileNaming.sanitize(stem)
            if stem.isEmpty { stem = "\(indexText)-\(base)_\(kind)" }
            return "\(stem).\(format.pathExtension)"
        }

        static func sanitize(_ value: String) -> String {
            let illegal = CharacterSet(charactersIn: "/\\?%*|\"<>:")
            return value.components(separatedBy: illegal)
                .joined(separator: "_")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var format: Format = .jpeg
    var quality: Double = 0.9
    var resize: Resize = .original
    var watermark = Watermark()
    var naming = FileNaming()
    var stripLocation = false
    var stripCreationDate = false
}

struct PhotoCameraMetadata: Sendable, Hashable {
    var make: String?
    var model: String?
    var lens: String?
    var focalLength: String?
    var aperture: String?
    var shutter: String?
    var iso: String?

    var displayModel: String? {
        let make = make?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var model = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !make.isEmpty, model.lowercased().hasPrefix(make.lowercased()) {
            model = String(model.dropFirst(make.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let result = [make, model].filter { !$0.isEmpty }.joined(separator: " ")
        return result.isEmpty ? nil : result
    }

    var exposureText: String? {
        let parts = [focalLength, aperture, shutter, iso].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "  ")
    }

    static func extract(from data: Data) -> PhotoCameraMetadata? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]

        func string(_ value: Any?) -> String? {
            if let text = value as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let number = value as? NSNumber { return number.stringValue }
            return nil
        }

        var metadata = PhotoCameraMetadata(
            make: string(tiff?[kCGImagePropertyTIFFMake]),
            model: string(tiff?[kCGImagePropertyTIFFModel]),
            lens: string(exif?[kCGImagePropertyExifLensModel]),
            focalLength: nil,
            aperture: nil,
            shutter: nil,
            iso: nil
        )

        if let focal = exif?[kCGImagePropertyExifFocalLength] as? NSNumber {
            metadata.focalLength = "\(Int(round(focal.doubleValue)))mm"
        }
        if let fNumber = exif?[kCGImagePropertyExifFNumber] as? NSNumber {
            metadata.aperture = "f/\(formatNumber(fNumber.doubleValue))"
        }
        if let exposure = exif?[kCGImagePropertyExifExposureTime] as? NSNumber, exposure.doubleValue > 0 {
            let seconds = exposure.doubleValue
            if seconds < 1 {
                metadata.shutter = "1/\(Int(round(1.0 / seconds)))s"
            } else {
                metadata.shutter = "\(formatNumber(seconds))s"
            }
        }
        if let isoArray = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let iso = isoArray.first {
            metadata.iso = "ISO \(iso.intValue)"
        }
        return metadata
    }

    private static func formatNumber(_ value: Double) -> String {
        if abs(value.rounded() - value) < 0.01 { return String(Int(value.rounded())) }
        return String(format: "%.1f", value)
    }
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
        processingDate: Date = Date(),
        camera: PhotoCameraMetadata? = nil,
        logoData: Data? = nil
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

        if options.watermark.enabled {
            let settings = options.watermark
            let logo = settings.logoEnabled ? UIImage(data: logoData ?? Data()) : nil
            switch settings.style {
            case .floating:
                let watermarkText = settings.displayText(
                    captureDate: captureDate,
                    processingDate: processingDate
                )
                if watermarkText != nil || logo != nil {
                    image = try renderFloatingWatermark(
                        watermarkText,
                        logo: logo,
                        on: image,
                        settings: settings,
                        fillOpaqueBackground: options.format != .png
                    )
                }
            case .cameraPlate:
                let dateText = settings.includeTime
                    ? settings.timeText(captureDate: captureDate, processingDate: processingDate)
                    : nil
                image = try renderCameraPlate(
                    on: image,
                    settings: settings,
                    title: settings.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    dateText: dateText,
                    camera: camera,
                    logo: logo
                )
            }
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

    private static func renderFloatingWatermark(
        _ text: String?,
        logo: UIImage?,
        on image: CGImage,
        settings: PhotoConvertOptions.Watermark,
        fillOpaqueBackground: Bool
    ) throws -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let imageRect = CGRect(x: 0, y: 0, width: width, height: height)
        let margin = max(width * 0.035, 18)
        let fontSize = max(16, width * CGFloat(settings.fontSizeRatio))

        let alignment: NSTextAlignment
        switch settings.position {
        case .topLeft, .middleLeft, .bottomLeft: alignment = .left
        case .topCenter, .center, .bottomCenter: alignment = .center
        case .topRight, .middleRight, .bottomRight: alignment = .right
        }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byTruncatingTail
        paragraphStyle.alignment = alignment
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

        let maxContentWidth = max(1, width - margin * 2)
        let maxTextHeight = fontSize * 4.8
        var textSize = CGSize.zero
        if let text, !text.isEmpty {
            let measured = text.boundingRect(
                with: CGSize(width: maxContentWidth, height: maxTextHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: attributes,
                context: nil
            ).size
            textSize = CGSize(width: min(ceil(measured.width), maxContentWidth),
                              height: min(ceil(measured.height), maxTextHeight))
        }

        var logoSize = CGSize.zero
        if let logo {
            let maxLogoWidth = width * CGFloat(settings.logoScaleRatio)
            let maxLogoHeight = fontSize * 3.4
            let scale = min(maxLogoWidth / max(logo.size.width, 1),
                            maxLogoHeight / max(logo.size.height, 1))
            logoSize = CGSize(width: logo.size.width * scale, height: logo.size.height * scale)
        }

        let itemSpacing = (textSize.height > 0 && logoSize.height > 0) ? fontSize * 0.42 : 0
        let contentWidth = max(textSize.width, logoSize.width)
        let contentHeight = textSize.height + itemSpacing + logoSize.height

        let x: CGFloat
        let y: CGFloat
        switch settings.position {
        case .topLeft, .middleLeft, .bottomLeft:
            x = margin
        case .topCenter, .center, .bottomCenter:
            x = (width - contentWidth) / 2
        case .topRight, .middleRight, .bottomRight:
            x = width - contentWidth - margin
        }

        switch settings.position {
        case .topLeft, .topCenter, .topRight:
            y = margin
        case .middleLeft, .center, .middleRight:
            y = (height - contentHeight) / 2
        case .bottomLeft, .bottomCenter, .bottomRight:
            y = height - contentHeight - margin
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

            var cursorY = y
            if let logo {
                let logoX: CGFloat
                switch alignment {
                case .left: logoX = x
                case .right: logoX = x + contentWidth - logoSize.width
                default: logoX = x + (contentWidth - logoSize.width) / 2
                }
                logo.draw(in: CGRect(x: logoX, y: cursorY, width: logoSize.width, height: logoSize.height))
                cursorY += logoSize.height + itemSpacing
            }

            if let text, textSize.height > 0 {
                text.draw(
                    with: CGRect(x: x, y: cursorY, width: contentWidth, height: textSize.height),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: attributes,
                    context: nil
                )
            }
        }
        guard let result = rendered.cgImage else { throw ConversionError.encode }
        return result
    }

    private static func renderCameraPlate(
        on image: CGImage,
        settings: PhotoConvertOptions.Watermark,
        title: String,
        dateText: String?,
        camera: PhotoCameraMetadata?,
        logo: UIImage?
    ) throws -> CGImage {
        let width = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let barHeight = max(76, min(168, width * 0.125))
        let canvasSize = CGSize(width: width, height: imageHeight + barHeight)
        let padding = barHeight * 0.24

        let background = UIColor(
            red: settings.plateInk.red,
            green: settings.plateInk.green,
            blue: settings.plateInk.blue,
            alpha: 1
        )
        let foreground: UIColor = isLightColor(settings.plateInk) ? .black : .white
        let secondary = foreground.withAlphaComponent(0.62)

        let primaryFont = UIFont.systemFont(ofSize: barHeight * 0.235, weight: .semibold)
        let secondaryFont = UIFont.systemFont(ofSize: barHeight * 0.165, weight: .medium)
        let rightFont = UIFont.systemFont(ofSize: barHeight * 0.175, weight: .semibold)

        let primaryText: String = {
            if !title.isEmpty { return title }
            if settings.showCameraModel, let model = camera?.displayModel { return model }
            return "调色盘助手"
        }()
        let secondaryText: String? = {
            if !title.isEmpty, settings.showCameraModel, let model = camera?.displayModel, model != primaryText {
                return model
            }
            return camera?.lens
        }()

        var rightLines: [String] = []
        if settings.showExposure, let exposure = camera?.exposureText { rightLines.append(exposure) }
        if let dateText, !dateText.isEmpty { rightLines.append(dateText) }
        let rightText = rightLines.joined(separator: "\n")

        let paragraphLeft = NSMutableParagraphStyle()
        paragraphLeft.lineBreakMode = .byTruncatingTail
        paragraphLeft.alignment = .left
        paragraphLeft.lineSpacing = barHeight * 0.06

        let paragraphRight = NSMutableParagraphStyle()
        paragraphRight.lineBreakMode = .byTruncatingTail
        paragraphRight.alignment = .right
        paragraphRight.lineSpacing = barHeight * 0.06

        let rightMaxWidth = width * 0.43
        let rightSize = rightText.isEmpty ? .zero : rightText.boundingRect(
            with: CGSize(width: rightMaxWidth, height: barHeight),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: rightFont, .paragraphStyle: paragraphRight],
            context: nil
        ).size

        var logoSize = CGSize.zero
        if let logo {
            let maxLogoHeight = barHeight * 0.48
            let maxLogoWidth = width * 0.18
            let scale = min(maxLogoWidth / max(logo.size.width, 1),
                           maxLogoHeight / max(logo.size.height, 1))
            logoSize = CGSize(width: logo.size.width * scale, height: logo.size.height * scale)
        }
        let logoSpacing = logoSize.width > 0 ? padding * 0.7 : 0
        let leftWidth = width - padding * 2 - rightSize.width - padding * 0.8 - logoSize.width - logoSpacing

        let primarySize = primaryText.boundingRect(
            with: CGSize(width: max(1, leftWidth), height: barHeight * 0.34),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: primaryFont, .paragraphStyle: paragraphLeft],
            context: nil
        ).size
        let secondarySize = secondaryText?.boundingRect(
            with: CGSize(width: max(1, leftWidth), height: barHeight * 0.26),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: secondaryFont, .paragraphStyle: paragraphLeft],
            context: nil
        ).size ?? .zero
        let textBlockHeight = primarySize.height + (secondaryText == nil ? 0 : barHeight * 0.06 + secondarySize.height)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)
        let rendered = renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: canvasSize))
            UIImage(cgImage: image).draw(in: CGRect(x: 0, y: 0, width: width, height: imageHeight))

            let barRect = CGRect(x: 0, y: imageHeight, width: width, height: barHeight)
            background.setFill()
            context.fill(barRect)
            foreground.withAlphaComponent(0.16).setFill()
            context.fill(CGRect(x: 0, y: imageHeight, width: width, height: max(1, width * 0.002)))

            var leftX = padding
            if logoSize.width > 0, let logo {
                let logoY = imageHeight + (barHeight - logoSize.height) / 2
                logo.draw(in: CGRect(x: leftX, y: logoY, width: logoSize.width, height: logoSize.height))
                leftX += logoSize.width + logoSpacing
            }

            let textY = imageHeight + (barHeight - textBlockHeight) / 2
            primaryText.draw(
                with: CGRect(x: leftX, y: textY, width: leftWidth, height: primarySize.height + 2),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [.font: primaryFont, .foregroundColor: foreground, .paragraphStyle: paragraphLeft],
                context: nil
            )
            if let secondaryText {
                secondaryText.draw(
                    with: CGRect(x: leftX,
                                 y: textY + primarySize.height + barHeight * 0.06,
                                 width: leftWidth,
                                 height: secondarySize.height + 2),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: [.font: secondaryFont, .foregroundColor: secondary, .paragraphStyle: paragraphLeft],
                    context: nil
                )
            }

            if !rightText.isEmpty {
                rightText.draw(
                    with: CGRect(x: width - padding - rightMaxWidth,
                                 y: imageHeight + (barHeight - rightSize.height) / 2,
                                 width: rightMaxWidth,
                                 height: rightSize.height + 2),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: [.font: rightFont, .foregroundColor: foreground, .paragraphStyle: paragraphRight],
                    context: nil
                )
            }
        }
        guard let result = rendered.cgImage else { throw ConversionError.encode }
        return result
    }

    private static func isLightColor(_ ink: PhotoConvertOptions.Watermark.Ink) -> Bool {
        let luminance = 0.2126 * ink.red + 0.7152 * ink.green + 0.0722 * ink.blue
        return luminance > 0.6
    }

    static func outputFilename(
        original: String,
        index: Int,
        format: PhotoConvertOptions.Format,
        watermarked: Bool
    ) -> String {
        PhotoConvertOptions.FileNaming().filename(
            original: original,
            index: index,
            kind: watermarked ? "watermarked" : "converted",
            date: nil,
            format: format
        )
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
    @Published var logoData: Data?
    @Published var errorMessage: String?

    private let logoURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("palettify-watermark-logo.dat")
    private let optionsStorageKey = "palettify.photoConvertOptions.v1"
    private var cancellables = Set<AnyCancellable>()

    init() {
        if let data = UserDefaults.standard.data(forKey: optionsStorageKey),
           let savedOptions = try? JSONDecoder().decode(PhotoConvertOptions.self, from: data) {
            _options = Published(initialValue: savedOptions)
        }
        logoData = try? Data(contentsOf: logoURL)

        $options
            .dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] options in
                guard let self,
                      let data = try? JSONEncoder().encode(options) else { return }
                UserDefaults.standard.set(data, forKey: self.optionsStorageKey)
            }
            .store(in: &cancellables)
    }

    func setWatermarkEnabled(_ enabled: Bool) {
        options.watermark.enabled = enabled
        guard enabled else { return }

        let settings = options.watermark
        let hasCaption = !settings.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasLogo = settings.logoEnabled && logoData != nil
        if settings.style == .floating,
           !hasCaption,
           !settings.includeTime,
           !hasLogo {
            options.watermark.includeTime = true
        }
    }

    var watermarkValidationMessage: String? {
        let settings = options.watermark
        guard settings.enabled else { return nil }

        if settings.logoEnabled && logoData == nil {
            return "已开启 Logo 水印，但还没有选择 Logo 图片。请选择 Logo，或关闭“添加 Logo 图片”。"
        }

        if settings.style == .floating {
            let hasCaption = !settings.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasLogo = settings.logoEnabled && logoData != nil
            if !hasCaption && !settings.includeTime && !hasLogo {
                return "水印还没有内容：请填写署名、开启时间水印或选择 Logo。"
            }
        }
        return nil
    }

    func setLogo(_ data: Data?) {
        logoData = data
        try? FileManager.default.createDirectory(
            at: logoURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data {
            try? data.write(to: logoURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: logoURL)
        }
    }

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

        if let watermarkError = watermarkValidationMessage {
            errorMessage = watermarkError
            return
        }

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
            let logo = logoData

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
                let camera = PhotoCameraMetadata.extract(from: sourceData)
                let converted = try await Task.detached(priority: .userInitiated) {
                    try PhotoConverter.convert(
                        sourceData,
                        options: conversionOptions,
                        captureDate: captureDate,
                        processingDate: processingDate,
                        camera: camera,
                        logoData: logo
                    )
                }.value

                let watermarkSettings = conversionOptions.watermark
                let hasWatermarkContent = watermarkSettings.style == .cameraPlate
                    || watermarkSettings.displayText(
                        captureDate: captureDate,
                        processingDate: processingDate
                    ) != nil
                    || (watermarkSettings.logoEnabled && logo != nil)
                let watermarked = watermarkSettings.enabled && hasWatermarkContent
                let filename = conversionOptions.naming.filename(
                    original: loaded.filename,
                    index: index,
                    kind: watermarked ? "watermarked" : "converted",
                    date: captureDate,
                    format: conversionOptions.format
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
                    if conversionOptions.stripCreationDate {
                        request.creationDate = Date()
                    } else {
                        request.creationDate = item.asset.creationDate
                    }
                    if !conversionOptions.stripLocation && !conversionOptions.stripCreationDate {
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

struct WatermarkTemplate: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var settings: PhotoConvertOptions.Watermark
}

@MainActor
final class WatermarkTemplateStore: ObservableObject {
    @Published private(set) var templates: [WatermarkTemplate] = []
    private let storageKey = "palettify.watermarkTemplates.v1"

    init() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([WatermarkTemplate].self, from: data) else { return }
        templates = decoded
    }

    func add(name: String, settings: PhotoConvertOptions.Watermark) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let template = WatermarkTemplate(
            id: UUID(),
            name: trimmed.isEmpty ? "模板 \(templates.count + 1)" : trimmed,
            settings: settings
        )
        templates.insert(template, at: 0)
        persist()
    }

    func remove(_ template: WatermarkTemplate) {
        templates.removeAll { $0.id == template.id }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(templates) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

struct PhotoToolboxView: View {
    @StateObject private var model = PhotoConvertModel()
    @StateObject private var templateStore = WatermarkTemplateStore()
    @State private var showPicker = false
    @State private var showLogoPicker = false
    @State private var logoPickerItem: PhotosPickerItem?
    @State private var templateName = ""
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
                Section("Iris 原生调色") {
                    NavigationLink {
                        NativeIrisEditorView()
                    } label: {
                        Label("打开原生调色工作台", systemImage: "paintpalette")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text("使用 SwiftUI 与 Core Image 在本地完成滤镜、曝光、对比、饱和、色温和锐度调节，成品直接保存到系统相册。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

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

                Section("更多照片工具") {
                    NavigationLink {
                        PhotoStitchView()
                    } label: {
                        Label("长图拼接", systemImage: "rectangle.stack")
                    }
                    NavigationLink {
                        PhotoGridView()
                    } label: {
                        Label("九宫格切图", systemImage: "square.grid.3x3")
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
                    Toggle("不保留原拍摄时间", isOn: $model.options.stripCreationDate)
                } header: {
                    Text("输出与隐私")
                } footer: {
                    Text("重新编码时不会复制原文件的 EXIF 相机参数；位置和拍摄时间通过系统相册元数据恢复。开启隐私选项后，新副本不会带入原位置/原拍摄时间。转换副本不会携带摄影风格 MakerNote，需要调色盘的照片请使用首页“生成风格副本”。")
                }

                Section {
                    Toggle("启用水印（署名 / 时间 / Logo）", isOn: Binding(
                        get: { model.options.watermark.enabled },
                        set: { model.setWatermarkEnabled($0) }
                    ))
                    if model.options.watermark.enabled,
                       let watermarkWarning = model.watermarkValidationMessage {
                        Label(watermarkWarning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if model.options.watermark.enabled {
                        Picker("水印样式", selection: $model.options.watermark.style) {
                            ForEach(PhotoConvertOptions.Watermark.Style.allCases) { style in
                                Text(style.displayName).tag(style)
                            }
                        }

                        TextField("署名 / 自定义标题，例如 @你的名字", text: $model.options.watermark.text)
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

                        if model.options.watermark.style == .floating {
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

                            Picker("文字颜色", selection: $model.options.watermark.ink) {
                                ForEach(PhotoConvertOptions.Watermark.Ink.allCases) { ink in
                                    Text(ink.displayName).tag(ink)
                                }
                            }
                        } else {
                            Toggle("显示相机机型", isOn: $model.options.watermark.showCameraModel)
                            Toggle("显示焦距 / 光圈 / 快门 / ISO", isOn: $model.options.watermark.showExposure)
                            Picker("铭牌底色", selection: $model.options.watermark.plateInk) {
                                Text("黑色").tag(PhotoConvertOptions.Watermark.Ink.black)
                                Text("白色").tag(PhotoConvertOptions.Watermark.Ink.white)
                                Text("蓝色").tag(PhotoConvertOptions.Watermark.Ink.blue)
                            }
                            Text("相机参数来自原片 EXIF；截图、转存图或系统已清除元数据的照片可能没有完整参数，此时会显示自定义标题和时间。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Toggle("添加 Logo 图片", isOn: $model.options.watermark.logoEnabled)
                        if model.options.watermark.logoEnabled {
                            Button {
                                showLogoPicker = true
                            } label: {
                                Label(model.logoData == nil ? "选择 Logo（建议透明 PNG）" : "更换 Logo", systemImage: "photo.badge.plus")
                            }
                            if let logoData = model.logoData, let logo = UIImage(data: logoData) {
                                HStack {
                                    Image(uiImage: logo)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 72, height: 44)
                                        .padding(6)
                                        .background(Color.secondary.opacity(0.12))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Button("移除") { model.setLogo(nil) }
                                        .font(.subheadline)
                                    Spacer()
                                }
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Logo 大小 \(model.options.watermark.logoScaleRatio * 100, specifier: "%.0f")% 图宽")
                                    .font(.subheadline)
                                Slider(value: $model.options.watermark.logoScaleRatio, in: 0.08...0.45, step: 0.01)
                            }
                        }

                        Divider()
                        TextField("模板名称，例如 白底署名", text: $templateName)
                        Button {
                            templateStore.add(name: templateName, settings: model.options.watermark)
                            templateName = ""
                        } label: {
                            Label("保存当前水印为模板", systemImage: "tray.and.arrow.down")
                        }
                        ForEach(templateStore.templates) { template in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(template.name).font(.subheadline.weight(.medium))
                                    Text(template.settings.style.displayName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("应用") {
                                    model.options.watermark = template.settings
                                }
                                .font(.subheadline.weight(.semibold))
                                Button(role: .destructive) {
                                    templateStore.remove(template)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                } header: {
                    Text("批量水印与模板")
                } footer: {
                    Text("署名、时间、相机铭牌和 Logo 都会直接绘制到新图片中；时间优先读取原片拍摄时间。模板保存在本机，Logo 图片也只保存在本 App 沙盒。不会修改原始照片。")
                }

                Section {
                    TextField("文件名模板", text: $model.options.naming.pattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Stepper("起始序号：\(model.options.naming.startIndex)", value: $model.options.naming.startIndex, in: 0...9999)
                    Picker("序号位数", selection: $model.options.naming.indexPadding) {
                        Text("1 位").tag(1)
                        Text("2 位").tag(2)
                        Text("3 位").tag(3)
                        Text("4 位").tag(4)
                    }
                    Text("可用变量：{index} 序号、{name} 原文件名、{date} 拍摄时间、{kind} 处理类型。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("示例：\(model.options.naming.filename(original: "IMG_1234", index: 0, kind: "watermarked", date: Date(), format: model.options.format))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } header: {
                    Text("批量文件名")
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
            .photosPicker(isPresented: $showLogoPicker, selection: $logoPickerItem, matching: .images)
            .onChange(of: logoPickerItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    let data = try? await newItem.loadTransferable(type: Data.self)
                    if let data { model.setLogo(data) }
                    logoPickerItem = nil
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

// MARK: - Stitch and grid tools

enum PhotoLayoutRenderer {
    enum LayoutError: LocalizedError {
        case decode
        case encode
        case crop

        var errorDescription: String? {
            switch self {
            case .decode: return "有图片无法解码，请确认原图已从 iCloud 下载。"
            case .encode: return "生成图片失败，可尝试减少图片数量或降低输出尺寸。"
            case .crop: return "切图时无法读取图片裁剪区域。"
            }
        }
    }

    static func stitch(
        _ dataList: [Data],
        vertical: Bool,
        crossEdge: CGFloat,
        spacingRatio: Double,
        backgroundWhite: Bool
    ) throws -> Data {
        let images = dataList.compactMap { UIImage(data: $0) }
        guard !images.isEmpty, images.count == dataList.count else { throw LayoutError.decode }

        let spacing = crossEdge * CGFloat(spacingRatio)
        var canvasWidth: CGFloat
        var canvasHeight: CGFloat

        if vertical {
            canvasWidth = crossEdge + spacing * 2
            canvasHeight = spacing
            for image in images {
                let ratio = image.size.height / max(image.size.width, 1)
                canvasHeight += crossEdge * ratio + spacing
            }
        } else {
            canvasHeight = crossEdge + spacing * 2
            canvasWidth = spacing
            for image in images {
                let ratio = image.size.width / max(image.size.height, 1)
                canvasWidth += crossEdge * ratio + spacing
            }
        }

        let maxCanvasEdge: CGFloat = 12_000
        let scale = min(1, maxCanvasEdge / max(canvasWidth, canvasHeight))
        let outputSize = CGSize(width: canvasWidth * scale, height: canvasHeight * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: outputSize, format: format)
        let rendered = renderer.image { rendererContext in
            (backgroundWhite ? UIColor.white : UIColor.black).setFill()
            rendererContext.fill(CGRect(origin: .zero, size: outputSize))
            rendererContext.cgContext.scaleBy(x: scale, y: scale)

            var offset = spacing
            for image in images {
                if vertical {
                    let drawWidth = crossEdge
                    let drawHeight = crossEdge * image.size.height / max(image.size.width, 1)
                    image.draw(in: CGRect(x: spacing, y: offset, width: drawWidth, height: drawHeight))
                    offset += drawHeight + spacing
                } else {
                    let drawHeight = crossEdge
                    let drawWidth = crossEdge * image.size.width / max(image.size.height, 1)
                    image.draw(in: CGRect(x: offset, y: spacing, width: drawWidth, height: drawHeight))
                    offset += drawWidth + spacing
                }
            }
        }

        guard let jpeg = rendered.jpegData(compressionQuality: 0.92) else { throw LayoutError.encode }
        return jpeg
    }

    static func gridCells(from data: Data, squareCrop: Bool) throws -> [Data] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw LayoutError.decode
        }
        let maxEdge = 4096
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCache: false
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw LayoutError.decode
        }

        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let cropRect: CGRect
        if squareCrop {
            let side = min(width, height)
            cropRect = CGRect(x: (width - side) / 2, y: (height - side) / 2, width: side, height: side)
        } else {
            cropRect = CGRect(x: 0, y: 0, width: width, height: height)
        }

        guard let cropped = image.cropping(to: cropRect) else { throw LayoutError.crop }
        let cellWidth = CGFloat(cropped.width) / 3
        let cellHeight = CGFloat(cropped.height) / 3
        var result: [Data] = []
        result.reserveCapacity(9)

        for row in 0..<3 {
            for column in 0..<3 {
                let rect = CGRect(
                    x: CGFloat(column) * cellWidth,
                    y: CGFloat(row) * cellHeight,
                    width: cellWidth,
                    height: cellHeight
                )
                guard let cell = cropped.cropping(to: rect) else { throw LayoutError.crop }
                let uiImage = UIImage(cgImage: cell, scale: 1, orientation: .up)
                guard let jpeg = uiImage.jpegData(compressionQuality: 0.94) else {
                    throw LayoutError.encode
                }
                result.append(jpeg)
            }
        }
        return result
    }
}

@MainActor
final class PhotoStitchModel: ObservableObject {
    enum Direction: String, CaseIterable, Identifiable {
        case vertical
        case horizontal

        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .vertical: return "竖向长图"
            case .horizontal: return "横向拼接"
            }
        }
    }

    @Published var assets: [PHAsset] = []
    @Published var direction: Direction = .vertical
    @Published var crossEdge: Double = 1600
    @Published var spacing: Double = 12
    @Published var whiteBackground = true
    @Published private(set) var isProcessing = false
    @Published private(set) var savedCount = 0
    @Published private(set) var outputURLs: [URL] = []
    @Published var errorMessage: String?

    func setAssets(_ assets: [PHAsset]) {
        self.assets = assets
        savedCount = 0
        outputURLs = []
        errorMessage = nil
    }

    func start() async {
        guard assets.count >= 2 else {
            errorMessage = "请至少选择两张照片进行拼接。"
            return
        }
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }

        do {
            let service = PhotoLibraryService()
            try await service.requireReadWriteAccess()
            let directory = try TemporaryFiles.newDirectory()
            let selected = assets
            let vertical = direction == .vertical
            let edge = CGFloat(crossEdge)
            let spacingRatio = spacing / max(crossEdge, 1)
            let backgroundWhite = whiteBackground

            var dataList: [Data] = []
            var firstDate: Date?
            for asset in selected {
                let loaded = try await service.loadPhotoData(asset)
                dataList.append(loaded.data)
                if firstDate == nil { firstDate = asset.creationDate }
            }

            let result = try await Task.detached(priority: .userInitiated) {
                try PhotoLayoutRenderer.stitch(
                    dataList,
                    vertical: vertical,
                    crossEdge: edge,
                    spacingRatio: spacingRatio,
                    backgroundWhite: backgroundWhite
                )
            }.value

            let url = directory.appendingPathComponent(String(format: "stitch-%@.jpg", String(UUID().uuidString.prefix(8))))
            try result.write(to: url, options: .atomic)

            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = url.lastPathComponent
                options.uniformTypeIdentifier = UTType.jpeg.identifier
                request.addResource(with: .photo, fileURL: url, options: options)
                request.creationDate = firstDate ?? Date()
            }

            savedCount = 1
            outputURLs = [url]
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct PhotoStitchView: View {
    @StateObject private var model = PhotoStitchModel()
    @State private var showPicker = false

    var body: some View {
        Form {
            Section {
                Button {
                    showPicker = true
                } label: {
                    Label(model.assets.isEmpty ? "选择多张照片" : "重新选择（已选 \(model.assets.count) 张）",
                          systemImage: "photo.stack")
                }
                if model.assets.count == 1 {
                    Text("长图拼接建议选择 2 张以上；仍可继续选择。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("拼接方式") {
                Picker("方向", selection: $model.direction) {
                    ForEach(PhotoStitchModel.Direction.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("基准边 \(Int(model.crossEdge)) px")
                        .font(.subheadline)
                    Slider(value: $model.crossEdge, in: 720...2400, step: 80)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("间距 \(Int(model.spacing)) px")
                        .font(.subheadline)
                    Slider(value: $model.spacing, in: 0...60, step: 2)
                }
                Picker("背景", selection: $model.whiteBackground) {
                    Text("白色").tag(true)
                    Text("黑色").tag(false)
                }
            }

            Section {
                Button {
                    Task { await model.start() }
                } label: {
                    HStack {
                        Spacer()
                        if model.isProcessing {
                            ProgressView().padding(.trailing, 8)
                            Text("正在拼接…")
                        } else {
                            Label("生成并保存长图", systemImage: "square.and.arrow.down")
                        }
                        Spacer()
                    }
                }
                .disabled(model.assets.count < 2 || model.isProcessing)
            }

            if model.savedCount > 0 {
                Section {
                    Label("已保存拼接图", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    ShareLink(items: model.outputURLs) {
                        Label("分享拼接图", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .navigationTitle("长图拼接")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPicker) {
            QuickPhotoPicker { assets, message in
                model.errorMessage = message
                if !assets.isEmpty { model.setAssets(assets) }
            }
        }
        .alert("拼接提示", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

@MainActor
final class PhotoGridModel: ObservableObject {
    @Published var asset: PHAsset?
    @Published var squareCrop = true
    @Published private(set) var isProcessing = false
    @Published private(set) var savedCount = 0
    @Published private(set) var outputURLs: [URL] = []
    @Published var errorMessage: String?

    func setAssets(_ assets: [PHAsset]) {
        asset = assets.first
        savedCount = 0
        outputURLs = []
        errorMessage = nil
        if assets.count > 1 {
            errorMessage = "九宫格切图一次处理一张，已使用你选择的第一张照片。"
        }
    }

    func start() async {
        guard let asset else {
            errorMessage = "请先选择一张照片。"
            return
        }
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }

        do {
            let service = PhotoLibraryService()
            try await service.requireReadWriteAccess()
            let directory = try TemporaryFiles.newDirectory()
            let loaded = try await service.loadPhotoData(asset)
            let shouldCropSquare = squareCrop
            let cells = try await Task.detached(priority: .userInitiated) {
                try PhotoLayoutRenderer.gridCells(from: loaded.data, squareCrop: shouldCropSquare)
            }.value

            var urls: [URL] = []
            for (index, data) in cells.enumerated() {
                let url = directory.appendingPathComponent(String(format: "grid-%02d.jpg", index + 1))
                try data.write(to: url, options: .atomic)
                urls.append(url)
            }

            let creationDate = asset.creationDate
            try await PHPhotoLibrary.shared().performChanges {
                for url in urls {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = url.lastPathComponent
                    options.uniformTypeIdentifier = UTType.jpeg.identifier
                    request.addResource(with: .photo, fileURL: url, options: options)
                    request.creationDate = creationDate ?? Date()
                }
            }

            savedCount = urls.count
            outputURLs = urls
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct PhotoGridView: View {
    @StateObject private var model = PhotoGridModel()
    @State private var showPicker = false

    var body: some View {
        Form {
            Section {
                Button {
                    showPicker = true
                } label: {
                    Label(model.asset == nil ? "选择一张照片" : "重新选择照片", systemImage: "crop")
                }
                if let asset = model.asset {
                    Text("已选择 \(asset.pixelWidth)×\(asset.pixelHeight) 照片，将按从左到右、从上到下保存 9 张。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("切图方式") {
                Toggle("先居中裁剪为正方形", isOn: $model.squareCrop)
                Text("开启后更适合朋友圈/社交平台九宫格；关闭则按原图比例直接均分为 3×3。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Button {
                    Task { await model.start() }
                } label: {
                    HStack {
                        Spacer()
                        if model.isProcessing {
                            ProgressView().padding(.trailing, 8)
                            Text("正在切图…")
                        } else {
                            Label("生成并保存 9 张", systemImage: "square.grid.3x3")
                        }
                        Spacer()
                    }
                }
                .disabled(model.asset == nil || model.isProcessing)
            }

            if model.savedCount > 0 {
                Section {
                    Label("已保存 \(model.savedCount) 张切图", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    ShareLink(items: model.outputURLs) {
                        Label("分享全部切图", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .navigationTitle("九宫格切图")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPicker) {
            QuickPhotoPicker { assets, message in
                if let message { model.errorMessage = message }
                if !assets.isEmpty { model.setAssets(assets) }
            }
        }
        .alert("切图提示", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

// MARK: - Embedded Iris palette

/// Serves the bundled Iris web app over loopback HTTP. A real HTTP origin keeps
/// ES modules, WebAssembly, fetch and media APIs happier than file:// on iOS.
final class IrisLocalServer {
    private let root: URL
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "palettify.iris.server", attributes: .concurrent)
    private var listener: Int32 = -1
    private(set) var port: Int32 = 0

    init(root: URL) {
        self.root = root.standardizedFileURL
    }

    var entryURL: URL? {
        guard port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/index.html")
    }

    @discardableResult
    func start(preferredPort: UInt16 = 18472) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard listener < 0 else { return true }
        if let made = makeListener(preferredPort) {
            listener = made.0
            port = made.1
        } else if let made = makeListener(0) {
            listener = made.0
            port = made.1
        } else {
            return false
        }
        let fd = listener
        queue.async { [weak self] in self?.acceptLoop(fd) }
        return true
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        if listener >= 0 { close(listener); listener = -1 }
    }

    private func makeListener(_ wanted: UInt16) -> (Int32, Int32)? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(wanted).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { close(fd); return nil }

        var got = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &got) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard listen(fd, 24) == 0 else { close(fd); return nil }
        return (fd, Int32(UInt16(bigEndian: got.sin_port)))
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            var address = sockaddr()
            var length = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(fd, &address, &length)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            var timeout = timeval(tv_sec: 20, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var buffer = [UInt8](repeating: 0, count: 16384)
        var data = Data()
        var headerEnd = -1
        let separator = Data("\r\n\r\n".utf8)

        while headerEnd < 0 && data.count < 65536 {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(client, raw.baseAddress, raw.count)
            }
            if count <= 0 { break }
            data.append(buffer, count: count)
            if let range = data.range(of: separator) { headerEnd = range.upperBound }
        }
        guard headerEnd >= 0 else { return }

        let header = String(decoding: data.subdata(in: 0..<(headerEnd - 4)), as: UTF8.self)
        let lines = header.components(separatedBy: "\r\n")
        let requestParts = (lines.first ?? "").split(separator: " ")
        let method = requestParts.first.map(String.init) ?? "GET"
        let rawPath = requestParts.count > 1 ? String(requestParts[1]) : "/"

        guard method == "GET" || method == "HEAD" else {
            respond(client, status: "405 Method Not Allowed", type: "text/plain", body: Data("method".utf8))
            return
        }

        let pathWithoutQuery = rawPath.split(separator: "?").first.map(String.init) ?? "/"
        let relative = pathWithoutQuery == "/" ? "index.html" : String(pathWithoutQuery.dropFirst())
        let decoded = (relative.removingPercentEncoding ?? relative)
            .replacingOccurrences(of: "..", with: "")
        let fileURL = root.appendingPathComponent(decoded).standardizedFileURL

        guard fileURL.path == root.path || fileURL.path.hasPrefix(root.path + "/"),
              let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attributes[.size] as? NSNumber,
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            respond(client, status: "404 Not Found", type: "text/plain; charset=utf-8", body: Data("not found".utf8))
            return
        }
        defer { try? handle.close() }

        let cacheControl = decoded.hasPrefix("ml/") || decoded.hasPrefix("models/") || decoded.hasPrefix("ort/")
            ? "private, max-age=86400, immutable"
            : "no-store"
        sendHeader(
            client,
            status: "200 OK",
            type: mimeType(for: decoded),
            length: size.int64Value,
            cacheControl: cacheControl
        )
        guard method != "HEAD" else { return }

        while true {
            let chunk = handle.readData(ofLength: 262144)
            if chunk.isEmpty { break }
            if !writeAll(client, chunk) { break }
        }
    }

    private func respond(_ client: Int32, status: String, type: String, body: Data) {
        sendHeader(client, status: status, type: type, length: Int64(body.count), cacheControl: "no-store")
        _ = writeAll(client, body)
    }

    private func sendHeader(_ client: Int32, status: String, type: String, length: Int64, cacheControl: String) {
        let header = """
        HTTP/1.1 \(status)\r
        Content-Type: \(type)\r
        Content-Length: \(length)\r
        Connection: close\r
        Access-Control-Allow-Origin: *\r
        Cache-Control: \(cacheControl)\r
        \r

        """
        _ = writeAll(client, Data(header.utf8))
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "wasm": return "application/wasm"
        case "onnx": return "application/octet-stream"
        case "tflite": return "application/octet-stream"
        case "bin", "pb": return "application/octet-stream"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}

@MainActor
enum IrisSystemPresenter {
    static func topViewController(
        from controller: UIViewController? = nil
    ) -> UIViewController? {
        let root = controller
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: \.isKeyWindow)?
                .rootViewController
        if let navigation = root as? UINavigationController {
            return topViewController(from: navigation.visibleViewController)
        }
        if let tab = root as? UITabBarController {
            return topViewController(from: tab.selectedViewController)
        }
        if let presented = root?.presentedViewController {
            return topViewController(from: presented)
        }
        return root
    }

    static func share(_ urls: [URL]) {
        guard let controller = topViewController(), !urls.isEmpty else { return }
        let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(
                x: controller.view.bounds.midX,
                y: controller.view.bounds.maxY - 44,
                width: 0,
                height: 0
            )
        }
        controller.present(sheet, animated: true)
    }
}

private final class IrisFileWriter {
    let url: URL
    let handle: FileHandle
    let mime: String

    init(url: URL, mime: String) throws {
        self.url = url
        self.mime = mime
        FileManager.default.createFile(atPath: url.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) {
        try? handle.write(contentsOf: data)
    }

    func close() {
        try? handle.close()
    }
}

@MainActor
final class IrisExportBridge: NSObject, ObservableObject {
    @Published var toast: String?
    @Published private(set) var savedCount = 0
    @Published private(set) var outputURLs: [URL] = []
    var onClose: (() -> Void)?

    private let server: IrisLocalServer?
    private var writers: [String: IrisFileWriter] = [:]
    private let exportDirectory: URL

    override init() {
        exportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IrisExports", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)

        if let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "IrisWeb")
            ?? Bundle.main.url(forResource: "index", withExtension: "html") {
            server = IrisLocalServer(root: index.deletingLastPathComponent())
            server?.start()
        } else {
            server = nil
        }
        super.init()
    }

    var entryURL: URL? { server?.entryURL }

    private func show(_ text: String) {
        toast = text
    }

    private func begin(name rawName: String, mime: String) {
        let base = IrisExportBridge.sanitizeFilename(rawName)
        let url = exportDirectory.appendingPathComponent(base)
        try? FileManager.default.removeItem(at: url)
        writers[rawName] = try? IrisFileWriter(url: url, mime: mime)
    }

    private func appendChunk(name: String, base64: String) {
        guard let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else { return }
        writers[name]?.write(data)
    }

    private func finish(name: String) {
        guard let writer = writers.removeValue(forKey: name) else { return }
        writer.close()
        saveOrShare(url: writer.url, mime: writer.mime)
    }

    private func saveOrShare(url: URL, mime: String) {
        let ext = url.pathExtension.lowercased()
        let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tif", "tiff"]
        let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

        guard imageExtensions.contains(ext) || videoExtensions.contains(ext) else {
            outputURLs = [url]
            show("文件已生成，正在打开系统分享")
            IrisSystemPresenter.share([url])
            return
        }

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async {
                guard status == .authorized || status == .limited else {
                    self.show("没有相册写入权限，已打开系统分享")
                    self.outputURLs = [url]
                    IrisSystemPresenter.share([url])
                    return
                }

                PHPhotoLibrary.shared().performChanges {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = url.lastPathComponent
                    if imageExtensions.contains(ext) {
                        let typeIdentifier = UTType(filenameExtension: ext)?.identifier ?? UTType.image.identifier
                        options.uniformTypeIdentifier = typeIdentifier
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: options)
                    } else {
                        let typeIdentifier = UTType(filenameExtension: ext)?.identifier ?? UTType.movie.identifier
                        options.uniformTypeIdentifier = typeIdentifier
                        PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
                    }
                } completionHandler: { success, error in
                    DispatchQueue.main.async {
                        if success {
                            self.savedCount += 1
                            self.show("已保存 \(self.savedCount) 个 Iris 导出文件")
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                        } else {
                            self.outputURLs = [url]
                            self.show("保存相册失败，已打开系统分享")
                            IrisSystemPresenter.share([url])
                        }
                    }
                }
            }
        }
    }

    private static func sanitizeFilename(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let illegal = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        var cleaned = trimmed.components(separatedBy: illegal).joined(separator: "_")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            cleaned = "Iris-\(Int(Date().timeIntervalSince1970)).png"
        }
        if (cleaned as NSString).pathExtension.isEmpty {
            cleaned += ".png"
        }
        return cleaned
    }
}

extension IrisExportBridge: WKScriptMessageHandler {
    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "palettifyExport", let body = message.body as? [String: Any] else { return }
        let op = body["op"] as? String ?? ""
        if op == "close" {
            Task { @MainActor in self.onClose?() }
            return
        }
        let name = body["name"] as? String ?? "Iris-\(Int(Date().timeIntervalSince1970)).png"
        let mime = body["mime"] as? String ?? "application/octet-stream"
        let base64 = body["b64"] as? String ?? ""

        Task { @MainActor in
            switch op {
            case "begin": begin(name: name, mime: mime)
            case "chunk": appendChunk(name: name, base64: base64)
            case "end": finish(name: name)
            default: break
            }
        }
    }
}

final class IrisOpenPanelCoordinator: NSObject, WKUIDelegate, PHPickerViewControllerDelegate {
    private var panelCompletion: (([URL]?) -> Void)?

    @available(iOS 18.4, *)
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        panelCompletion = completionHandler
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = parameters.allowsMultipleSelection ? 0 : 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        Self.topViewController()?.present(picker, animated: true)
    }

    func pickerDidCancel(_ picker: PHPickerViewController) {
        picker.dismiss(animated: true)
        finish([])
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let completion = panelCompletion
        panelCompletion = nil
        Task {
            let urls = await Self.loadFiles(from: results)
            await MainActor.run { completion?(urls) }
        }
    }

    private func finish(_ urls: [URL]) {
        let completion = panelCompletion
        panelCompletion = nil
        completion?(urls)
    }

    private static func loadFiles(from results: [PHPickerResult]) async -> [URL] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("palettify-iris-import-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var urls: [URL] = []
        for (index, result) in results.enumerated() {
            let provider = result.itemProvider
            let imageType = provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .image) == true
            }
            let movieType = provider.registeredTypeIdentifiers.first {
                UTType($0)?.conforms(to: .movie) == true
            }
            let typeIdentifier = imageType ?? movieType ?? UTType.data.identifier
            let suggested = provider.suggestedName ?? "iris-asset-\(index)"
            let preferredExtension = UTType(typeIdentifier)?.preferredFilenameExtension ?? "dat"
            let filename = suggested.contains(".") ? suggested : "\(suggested).\(preferredExtension)"
            let target = directory.appendingPathComponent(filename)

            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { sourceURL, error in
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let sourceURL else {
                            continuation.resume(throwing: NSError(domain: "IrisPicker", code: 1))
                            return
                        }
                        do {
                            if FileManager.default.fileExists(atPath: target.path) {
                                try FileManager.default.removeItem(at: target)
                            }
                            try FileManager.default.copyItem(at: sourceURL, to: target)
                            continuation.resume()
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                urls.append(target)
            } catch {
                continue
            }
        }
        return urls
    }

    private static func topViewController(
        from controller: UIViewController? = nil
    ) -> UIViewController? {
        let root = controller
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: \.isKeyWindow)?
                .rootViewController
        if let navigation = root as? UINavigationController {
            return topViewController(from: navigation.visibleViewController)
        }
        if let tab = root as? UITabBarController {
            return topViewController(from: tab.selectedViewController)
        }
        if let presented = root?.presentedViewController {
            return topViewController(from: presented)
        }
        return root
    }
}

struct IrisWebView: UIViewRepresentable {
    let bridge: IrisExportBridge

    func makeCoordinator() -> IrisOpenPanelCoordinator {
        IrisOpenPanelCoordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let contentController = WKUserContentController()
        contentController.add(bridge, name: "palettifyExport")
        contentController.addUserScript(WKUserScript(
            source: IrisWebView.exportShim,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        configuration.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.uiDelegate = context.coordinator
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.contentInset = .zero
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.043, green: 0.043, blue: 0.051, alpha: 1)
        if let url = bridge.entryURL {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: IrisOpenPanelCoordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "palettifyExport")
    }

    static let exportShim = #"""
    (function () {
      if (window.__palettifyIrisBridge) return;
      window.__palettifyIrisBridge = true;
      var H = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.palettifyExport;
      if (!H) return;

      var hostStyle = document.createElement('style');
      hostStyle.textContent = [
        'html,body{background:#080b11!important;}',
        '#app{height:100dvh!important;}',
        '@media(max-width:899px){',
        '  html[data-ui="nova"] .topbar{margin-top:calc(10px + env(safe-area-inset-top,0px))!important;}',
        '  html[data-bar="edge"]:not([data-ui="focus"]) .topbar{padding-top:calc(10px + env(safe-area-inset-top,0px))!important;}',
        '}',
        'html[data-ui="focus"] .focus-bar{',
        '  padding-top:env(safe-area-inset-top,0px)!important;',
        '  height:calc(var(--focus-bar-h,56px) + env(safe-area-inset-top,0px))!important;',
        '  flex-basis:calc(var(--focus-bar-h,56px) + env(safe-area-inset-top,0px))!important;',
        '}',
        'html[data-ui="focus"] .tb-menu,',
        'html[data-ui="focus"] .export-menu{top:calc(var(--focus-bar-h,56px) + env(safe-area-inset-top,0px) + 8px)!important;}',
        'html:not([data-ui="focus"]):not([data-ui="nova"]) .dock{padding-bottom:env(safe-area-inset-bottom,0px);}',
        '@media(max-width:899px){',
        '  html[data-ui="nova"]:not([data-ui="focus"]) .dock{margin-bottom:calc(10px + env(safe-area-inset-bottom,0px))!important;}',
        '}',
        '.palettify-native-close{flex:0 0 auto!important;font-weight:700!important;color:var(--accent)!important;}',
        '#palettifyNativeCloseFocus{width:auto!important;padding:0 12px!important;font-size:12px!important;font-weight:700!important;}'
      ].join('\n');
      (document.head || document.documentElement).appendChild(hostStyle);

      var hasGesture = false;
      ['pointerdown', 'touchstart', 'mousedown', 'keydown'].forEach(function (type) {
        window.addEventListener(type, function () { hasGesture = true; }, true);
      });

      var blobs = new Map();
      var originalCreate = URL.createObjectURL;
      URL.createObjectURL = function (object) {
        var url = originalCreate.apply(URL, arguments);
        try { if (object instanceof Blob) blobs.set(url, object); } catch (e) {}
        return url;
      };
      var originalRevoke = URL.revokeObjectURL;
      URL.revokeObjectURL = function (url) {
        setTimeout(function () { blobs.delete(url); }, 10000);
        return originalRevoke.apply(URL, arguments);
      };

      function send(object) {
        try { H.postMessage(object); } catch (e) {}
      }

      function saveBlob(name, blob) {
        if (!blob || blob.size < 32) return;
        send({ op: 'begin', name: name, mime: blob.type || 'application/octet-stream' });
        var step = 32768;
        var position = 0;
        function readNext() {
          if (position >= blob.size) {
            send({ op: 'end', name: name });
            return;
          }
          var end = Math.min(position + step, blob.size);
          var reader = new FileReader();
          reader.onload = function () {
            var result = String(reader.result || '');
            var comma = result.indexOf(',');
            send({ op: 'chunk', name: name, b64: comma >= 0 ? result.slice(comma + 1) : result });
            position = end;
            readNext();
          };
          reader.onerror = function () {};
          reader.readAsDataURL(blob.slice(position, end));
        }
        readNext();
      }

      function filename(anchor) {
        return anchor.getAttribute('download') || anchor.download || ('Iris_' + Date.now() + '.png');
      }

      function intercept(anchor) {
        if (!hasGesture || !anchor || !anchor.hasAttribute || !anchor.hasAttribute('download')) return false;
        var name = filename(anchor);
        var href = anchor.href || '';
        var blob = blobs.get(href);
        if (blob) {
          saveBlob(name, blob);
          return true;
        }
        if (href.indexOf('blob:') === 0 || href.indexOf('data:') === 0) {
          fetch(href).then(function (response) { return response.blob(); })
            .then(function (value) { saveBlob(name, value); })
            .catch(function () {});
          return true;
        }
        return false;
      }

      document.addEventListener('click', function (event) {
        var node = event.target;
        while (node && node !== document && !(node.tagName === 'A' && node.hasAttribute('download'))) {
          node = node.parentElement;
        }
        if (node && intercept(node)) {
          event.preventDefault();
          event.stopPropagation();
        }
      }, true);

      var originalClick = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function () {
        if (intercept(this)) return;
        return originalClick.apply(this, arguments);
      };

      function bindNativeClose(button) {
        button.addEventListener('click', function (event) {
          event.preventDefault();
          event.stopPropagation();
          send({ op: 'close' });
        });
      }

      function installNativeClose() {
        var installed = true;

        if (!document.getElementById('palettifyNativeClose')) {
          var bar = document.querySelector('.topbar > .tb-side.left');
          if (bar) {
            var button = document.createElement('button');
            button.id = 'palettifyNativeClose';
            button.type = 'button';
            button.className = 'tbtn palettify-native-close';
            button.textContent = '完成';
            button.setAttribute('aria-label', '关闭 Iris 调色盘');
            bindNativeClose(button);
            bar.insertBefore(button, bar.firstChild);
          } else {
            installed = false;
          }
        }

        if (!document.getElementById('palettifyNativeCloseFocus')) {
          var focusBar = document.getElementById('focusBar');
          if (focusBar) {
            var focusButton = document.createElement('button');
            focusButton.id = 'palettifyNativeCloseFocus';
            focusButton.type = 'button';
            focusButton.className = 'fb-btn';
            focusButton.textContent = '完成';
            focusButton.setAttribute('aria-label', '关闭 Iris 调色盘');
            bindNativeClose(focusButton);
            focusBar.insertBefore(focusButton, focusBar.firstChild);
          }
        }

        return installed;
      }

      if (!installNativeClose()) {
        var closeObserver = new MutationObserver(function () {
          if (installNativeClose()) closeObserver.disconnect();
        });
        closeObserver.observe(document.documentElement, { childList: true, subtree: true });
      }
    })();
    """#
}

struct IrisPaletteView: View {
    @StateObject private var bridge = IrisExportBridge()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .top) {
            if bridge.entryURL != nil {
                IrisWebView(bridge: bridge)
                    .ignoresSafeArea(.container, edges: [.top, .bottom])
            } else {
                ContentUnavailableView(
                    "Iris 资源缺失",
                    systemImage: "paintpalette",
                    description: Text("没有在安装包中找到 Iris 网页资源，请重新构建完整 IPA。")
                )
            }

            if let toast = bridge.toast {
                Text(toast)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.72), in: Capsule())
                    .overlay {
                        Capsule().stroke(.white.opacity(0.12), lineWidth: 1)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 62)
                    .allowsHitTesting(false)
            }
        }
        .navigationBarHidden(true)
        .onAppear {
            bridge.onClose = { dismiss() }
        }
        .task(id: bridge.toast) {
            guard bridge.toast != nil else { return }
            try? await Task.sleep(for: .seconds(3.2))
            if !Task.isCancelled { bridge.toast = nil }
        }
    }
}
