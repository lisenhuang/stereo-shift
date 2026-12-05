import AVFoundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

final class PhotoWebShare {
    static let previewEyeLimit = 2048
    static let compactEyeLimit = 640

    // ImageIO bounds the longest edge of the whole bitmap. Packed stereo has two eyes across.
    static func previewPixelLimit(for size: CGSize, eyeLimit: Int, packed: Bool) -> Int {
        guard size.width > 0, size.height > 0 else { return packed ? eyeLimit * 2 : eyeLimit }
        let eyeEdge = max(packed ? size.width / 2 : size.width, size.height)
        let scale = min(1, CGFloat(eyeLimit) / eyeEdge)
        return max(1, Int(floor(max(size.width, size.height) * scale)))
    }

    static func uprightPixelSize(_ source: CGImageSource, at index: Int) -> CGSize {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    private let depthEstimator: DepthEstimator
    private let strength: Float
    private let options: Stereo3DOptions
    var selectedIDs: Set<String>?
    var pickedItems: [WebSharePickedItem] = []
    private var localIDs = [UUID: String]()
    private var webIDs = [String: UUID]()

    init(depthEstimator: DepthEstimator, strength: Float, options: Stereo3DOptions) {
        self.depthEstimator = depthEstimator
        self.strength = strength
        var applied = options
        applied.depthModel = .depthAnythingV2SmallF16
        applied.renderEngine = .metal
        applied.renderProfile = .ultraFast
        self.options = applied
    }

    static func permitsBrowsing(_ status: PHAuthorizationStatus) -> Bool {
        status == .authorized || status == .limited
    }

    private static var canReadLibrary: Bool { permitsBrowsing(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }

    var isAvailable: Bool { Self.canReadLibrary || (selectedIDs != nil && !pickedItems.isEmpty) }

    static func visibleIdentifiers(_ ids: [String]) -> Set<String> {
        guard !ids.isEmpty, canReadLibrary else { return [] }
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        var visible = Set<String>()
        assets.enumerateObjects { asset, _, _ in
            if !asset.isHidden { visible.insert(asset.localIdentifier) }
        }
        return visible
    }

    private var fetchOptions: PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return options
    }

    func page(offset: Int, limit: Int, kind: GalleryMediaType? = nil) -> (items: [GalleryPayloadItem], hasMore: Bool) {
        guard isAvailable else { return ([], false) }
        let picked = selectedIDs == nil ? [] : pickedItems.filter { kind == nil || $0.kind == kind }
        let options = fetchOptions
        if let kind {
            let type: PHAssetMediaType = kind == .video ? .video : .image
            options.predicate = NSPredicate(format: "mediaType == %d", type.rawValue)
        }
        let assets: PHFetchResult<PHAsset>?
        if !Self.canReadLibrary || selectedIDs?.isEmpty == true {
            assets = nil
        } else if let selectedIDs {
            assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(selectedIDs), options: options)
        } else {
            assets = PHAsset.fetchAssets(with: options)
        }
        let count = picked.count + (assets?.count ?? 0)
        guard offset < count else { return ([], false) }
        let end = offset + min(limit, count - offset)
        let formatter = ISO8601DateFormatter()
        let items = (offset..<end).compactMap { index -> GalleryPayloadItem? in
            if index < picked.count {
                let item = picked[index]
                let video = item.kind == .video
                return GalleryPayloadItem(id: "\(video ? "Video" : "Photo") \(index + 1)", type: item.kind.rawValue,
                    createdAt: "", mediaPath: "/photos/media/\(item.id.uuidString)", thumbnailPath: "/photos/thumb/\(item.id.uuidString)",
                    live: video)
            }
            guard let asset = assets?.object(at: index - picked.count) else { return nil }
            let local = asset.localIdentifier
            let id = webIDs[local] ?? UUID()
            webIDs[local] = id
            localIDs[id] = local
            let video = asset.mediaType == .video
            let date = asset.creationDate.map(formatter.string(from:)) ?? ""
            let token = id.uuidString
            return GalleryPayloadItem(id: "\(video ? "Video" : "Photo") \(index + 1)",
                type: video ? GalleryMediaType.video.rawValue : GalleryMediaType.image.rawValue, createdAt: date, mediaPath: "/photos/media/\(token)",
                thumbnailPath: "/photos/thumb/\(token)", live: video, spatial: asset.mediaSubtypes.contains(.spatialMedia),
                duration: video && asset.duration.isFinite ? asset.duration : nil)
        }
        return (items, end < count)
    }

    func item(_ id: UUID) -> PHAsset? {
        guard Self.canReadLibrary, let local = localIDs[id], selectedIDs?.contains(local) != false,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [local], options: fetchOptions).firstObject,
              !asset.isHidden else { return nil }
        return asset
    }

    func sharedItem(_ id: UUID) -> WebSharePhotoItem? {
        if selectedIDs != nil, let picked = pickedItems.first(where: { $0.id == id }) { return .picked(picked) }
        return item(id).map(WebSharePhotoItem.library)
    }

    func response(for source: WebSharePhotoItem, thumbnail: Bool, input: WebStereoInput, compact: Bool) async throws -> GalleryHTTPResponse {
        try Task.checkCancellation()
        switch source {
        case .library(let asset):
            return try await response(for: asset, thumbnail: thumbnail, input: input, compact: compact)
        case .picked(let item):
            let media = try await item.loadMedia()
            try Task.checkCancellation()
            let image: CGImage
            if item.kind == .video {
                let video = WebSharePickedVideo(media: media)
                if thumbnail {
                    image = try await video.thumbnail()
                } else {
                    let layout = try await WebStereoMedia.videoLayout(video.asset, filename: media.filename, spatial: false, input: input)
                    return GalleryHTTPResponse(liveVideo: LiveWebVideo(asset: video.asset, layout: layout,
                        strength: strength, options: options, depthEstimator: depthEstimator, pickedVideo: video))
                }
            } else if thumbnail {
                image = try media.imageThumbnail()
            } else {
                image = try await previewImage(data: media.data, filename: media.filename, spatial: false, input: input,
                                               eyeLimit: compact ? Self.compactEyeLimit : Self.previewEyeLimit)
            }
            try Task.checkCancellation()
            return GalleryHTTPResponse(200, ["Content-Type": "image/jpeg"], body: GalleryResponseBody(try AppGalleryLibrary.jpegData(for: image)))
        }
    }

    func response(for item: PHAsset, thumbnail: Bool, input: WebStereoInput = .auto, compact: Bool = false) async throws -> GalleryHTTPResponse {
        try Task.checkCancellation()
        if thumbnail {
            let request = PHImageRequestOptions()
            request.isNetworkAccessAllowed = true
            request.deliveryMode = .highQualityFormat
            request.resizeMode = .exact
            let image = try await PhotoWebLoad<UIImage>().get { finish in
                let manager = PHImageManager.default()
                let id = manager.requestImage(for: item, targetSize: CGSize(width: 320, height: 320),
                    contentMode: .aspectFit, options: request) { image, info in
                    guard !Self.isIntermediate(info) else { return }
                    finish(image, info?[PHImageErrorKey] as? Error)
                }
                return { manager.cancelImageRequest(id) }
            }
            guard let jpeg = image.jpegData(compressionQuality: 0.75) else { throw StereoPipelineError.photoDecodingFailed }
            return GalleryHTTPResponse(200, ["Content-Type": "image/jpeg"], body: GalleryResponseBody(jpeg))
        }

        let isSpatial = item.mediaSubtypes.contains(.spatialMedia)
        let resource = PHAssetResource.assetResources(for: item).first { $0.type == .photo || $0.type == .video }
        let filename = resource?.originalFilename ?? ""
        if item.mediaType == .video {
            let request = PHVideoRequestOptions()
            request.isNetworkAccessAllowed = true
            request.version = isSpatial ? .original : .current
            let asset = try await PhotoWebLoad<AVAsset>().get { finish in
                let manager = PHImageManager.default()
                let id = manager.requestAVAsset(forVideo: item, options: request) { asset, _, info in
                    finish(asset, info?[PHImageErrorKey] as? Error)
                }
                return { manager.cancelImageRequest(id) }
            }
            let layout = try await WebStereoMedia.videoLayout(asset, filename: filename, spatial: isSpatial, input: input)
            return GalleryHTTPResponse(liveVideo: LiveWebVideo(asset: asset, layout: layout,
                strength: strength, options: options, depthEstimator: depthEstimator))
        }

        let request = PHImageRequestOptions()
        request.version = isSpatial ? .original : .current
        request.isNetworkAccessAllowed = true
        let eyeLimit = compact ? Self.compactEyeLimit : Self.previewEyeLimit
        func renderedPreview() async throws -> CGImage {
            let sourceSize = CGSize(width: item.pixelWidth, height: item.pixelHeight)
            let side = Self.previewPixelLimit(for: sourceSize, eyeLimit: eyeLimit, packed: input != .mono)
            func fetchRendition(localOnly: Bool) async throws -> UIImage {
                let options = PHImageRequestOptions()
                options.version = .current
                options.isNetworkAccessAllowed = !localOnly
                options.deliveryMode = localOnly ? .fastFormat : .highQualityFormat
                options.resizeMode = localOnly ? .fast : .exact
                return try await PhotoWebLoad<UIImage>().get { finish in
                    let manager = PHImageManager.default()
                    let id = manager.requestImage(for: item, targetSize: CGSize(width: side, height: side),
                        contentMode: .aspectFit, options: options) { image, info in
                        // A fast request can finish with a degraded but usable local image.
                        guard localOnly || !Self.isIntermediate(info) else { return }
                        finish(image, info?[PHImageErrorKey] as? Error)
                    }
                    return { manager.cancelImageRequest(id) }
                }
            }
            let rendition: UIImage
            if compact, let local = try? await fetchRendition(localOnly: true) {
                rendition = local
            } else {
                try Task.checkCancellation()
                rendition = try await fetchRendition(localOnly: false)
            }
            try Task.checkCancellation()
            // PhotoKit can return an oriented or HDR UIImage. Flatten its displayed pixels
            // at the preview size before inference, without a full-size decode or JPEG round trip.
            func uprightImage(packed: Bool) throws -> CGImage {
                let size = rendition.size
                guard size.width > 0, size.height > 0 else { throw StereoPipelineError.photoDecodingFailed }
                let pixels = CGSize(width: size.width * rendition.scale, height: size.height * rendition.scale)
                let limit = Self.previewPixelLimit(for: pixels, eyeLimit: eyeLimit, packed: packed)
                let scale = min(rendition.scale, CGFloat(limit) / max(size.width, size.height))
                let target = CGSize(width: max(1, round(size.width * scale)), height: max(1, round(size.height * scale)))
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                format.preferredRange = .standard
                guard let image = UIGraphicsImageRenderer(size: target, format: format).image(actions: { _ in
                    rendition.draw(in: CGRect(origin: .zero, size: target))
                }).cgImage else { throw StereoPipelineError.photoDecodingFailed }
                return image
            }
            return try await stereoPreview(mono: uprightImage(packed: false), filename: filename, input: input) {
                try uprightImage(packed: true)
            }
        }

        let image: CGImage
        let isRaw = resource.flatMap { UTType($0.uniformTypeIdentifier) }?.conforms(to: .rawImage) == true
        if !isSpatial && (isRaw || compact) {
            // A ProRAW original can be tens of megabytes. Ask Photos for a bounded rendition up front.
            image = try await renderedPreview()
        } else {
            do {
                let data = try await PhotoWebLoad<Data>().get { finish in
                    let manager = PHImageManager.default()
                    let id = manager.requestImageDataAndOrientation(for: item, options: request) { data, _, _, info in
                        finish(data, info?[PHImageErrorKey] as? Error)
                    }
                    return { manager.cancelImageRequest(id) }
                }
                image = try await previewImage(data: data, filename: filename, spatial: isSpatial, input: input, eyeLimit: eyeLimit)
            } catch {
                try Task.checkCancellation()
                guard !isSpatial else { throw error }
                image = try await renderedPreview()
            }
        }
        return GalleryHTTPResponse(200, ["Content-Type": "image/jpeg"], body: GalleryResponseBody(try AppGalleryLibrary.jpegData(for: image)))
    }

    private static func isIntermediate(_ info: [AnyHashable: Any]?) -> Bool {
        info?[PHImageResultIsDegradedKey] as? Bool == true &&
            info?[PHImageErrorKey] == nil && info?[PHImageCancelledKey] as? Bool != true
    }

    func previewImage(data: Data, filename: String, spatial: Bool, input: WebStereoInput, eyeLimit: Int = PhotoWebShare.previewEyeLimit) async throws -> CGImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw StereoPipelineError.photoDecodingFailed }
        func image(_ index: Int, packed: Bool = false) throws -> CGImage {
            let maxDimension = Self.previewPixelLimit(for: Self.uprightPixelSize(source, at: index), eyeLimit: eyeLimit, packed: packed)
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxDimension]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
                throw StereoPipelineError.photoDecodingFailed
            }
            return image
        }
        if let pair = MediaPicker.spatialStereoIndices(from: source, imageCount: CGImageSourceGetCount(source)) {
            return try SpatialMediaConverter.makeSBSImage(from: StereoImagePair(left: image(pair.left),
                right: image(pair.right)), focusDotsEnabled: options.focusDotsEnabled)
        }
        guard !spatial else { throw StereoPipelineError.spatialImagePairUnavailable }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        return try await stereoPreview(mono: image(index), filename: filename, input: input) {
            try image(index, packed: true)
        }
    }

    private func stereoPreview(mono: CGImage, filename: String, input: WebStereoInput,
                               packed: () throws -> CGImage) async throws -> CGImage {
        if input == .sideBySide || (input == .auto && (WebStereoMedia.hasSBSName(filename) || WebStereoMedia.matchesEyes(mono))) {
            return try packed()
        }
        let pixels = try PixelBufferUtilities.makePixelBuffer(from: mono)
        let depth = try await depthEstimator.predictRawDepth(pixelBuffer: pixels, model: options.depthModel, quality: options.depthQuality)
        try Task.checkCancellation()
        let renderer = StereoRenderer(depthEstimator: depthEstimator)
        let sbs: CVPixelBuffer
        do {
            sbs = try renderer.makeSBS(from: pixels, rawDepth: depth, strength: strength, options: options)
        } catch StereoPipelineError.metalDeviceUnavailable where max(mono.width, mono.height) <= 640 {
            try Task.checkCancellation()
            var fallback = options
            fallback.renderEngine = .cpu
            sbs = try renderer.makeSBS(from: pixels, rawDepth: depth, strength: strength, options: fallback)
        }
        return try PixelBufferUtilities.makeCGImage(from: StereoFocusDots.addingIfEnabled(to: sbs, enabled: options.focusDotsEnabled))
    }
}

/// PhotoKit callbacks can arrive before the request ID or after cancellation.
private final class PhotoWebLoad<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var cancelRequest: (() -> Void)?
    private var cancelled = false

    func get(_ start: (@escaping (Value?, Error?) -> Void) -> () -> Void) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let stopped = lock.withLock {
                    if !cancelled { self.continuation = continuation }
                    return cancelled
                }
                if stopped { continuation.resume(throwing: CancellationError()); return }
                let cancel = start { value, error in
                    let waiting = self.lock.withLock {
                        defer { self.continuation = nil; self.cancelRequest = nil }
                        return self.continuation
                    }
                    if let value { waiting?.resume(returning: value) }
                    else { waiting?.resume(throwing: error ?? StereoPipelineError.mediaDecodingFailed) }
                }
                let cancelNow = lock.withLock {
                    if self.continuation != nil { self.cancelRequest = cancel }
                    return cancelled
                }
                if cancelNow { cancel() }
            }
        } onCancel: {
            let (waiting, cancel) = self.lock.withLock {
                self.cancelled = true
                defer { self.continuation = nil; self.cancelRequest = nil }
                return (self.continuation, self.cancelRequest)
            }
            cancel?()
            waiting?.resume(throwing: CancellationError())
        }
    }
}
