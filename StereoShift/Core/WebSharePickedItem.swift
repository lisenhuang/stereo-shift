import AVFoundation
import CoreTransferable
import Darwin
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// Map the picker representation during its import callback. Never retain its URL
// or write a media file in the app. The bytes are held only by the active request.
struct WebSharePickedMedia: Transferable {
    let data: Data
    let filename: String

    init(reading url: URL) throws {
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard let count = Int(exactly: size), count > 0 else { throw StereoPipelineError.mediaDecodingFailed }
        // Large videos must never fall back to allocating a buffer the size of the movie.
        guard let bytes = mmap(nil, count, PROT_READ, MAP_PRIVATE, file.fileDescriptor, 0), bytes != MAP_FAILED else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM)
        }
        data = Data(bytesNoCopy: bytes, count: count, deallocator: .unmap)
        filename = url.lastPathComponent
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image, shouldAttemptToOpenInPlace: true) {
            try WebSharePickedMedia(reading: $0.file)
        }
        FileRepresentation(importedContentType: .movie, shouldAttemptToOpenInPlace: true) {
            try WebSharePickedMedia(reading: $0.file)
        }
    }

    func imageThumbnail() throws -> CGImage {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 320]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
        else { throw StereoPipelineError.photoDecodingFailed }
        return image
    }
}

struct WebSharePickedItem {
    let id = UUID()
    let pickerItem: PhotosPickerItem
    let kind: GalleryMediaType
    let loadMedia: @Sendable () async throws -> WebSharePickedMedia

    init(pickerItem: PhotosPickerItem, kind: GalleryMediaType, loadMedia: @escaping @Sendable () async throws -> WebSharePickedMedia) {
        self.pickerItem = pickerItem
        self.kind = kind
        self.loadMedia = loadMedia
    }

    init(pickerItem: PhotosPickerItem) throws {
        let types = pickerItem.supportedContentTypes
        let kind: GalleryMediaType
        if types.contains(where: { $0.conforms(to: .image) }) { kind = .image }
        else if types.contains(where: { $0.conforms(to: .movie) }) { kind = .video }
        else { throw StereoPipelineError.photoPickerDataUnavailable }
        self.init(pickerItem: pickerItem, kind: kind) {
            try Task.checkCancellation()
            guard let media = try await pickerItem.loadTransferable(type: WebSharePickedMedia.self) else {
                throw StereoPipelineError.photoPickerDataUnavailable
            }
            try Task.checkCancellation()
            return media
        }
    }
}

// AVFoundation reads the requested movie ranges directly from the picker bytes.
final class WebSharePickedVideo: NSObject, AVAssetResourceLoaderDelegate {
    let asset: AVURLAsset
    private let media: WebSharePickedMedia
    private let contentType: UTType
    private let queue = DispatchQueue(label: "com.stereoshift.web-share-picked-video")

    init(media: WebSharePickedMedia) {
        self.media = media
        let ext = (media.filename as NSString).pathExtension
        contentType = UTType(filenameExtension: ext, conformingTo: .movie) ?? .quickTimeMovie
        let url = URL(string: "stereoshift-picked://media/")!.appendingPathComponent(media.filename)
        asset = AVURLAsset(url: url)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let size = Int64(media.data.count)
        if let info = request.contentInformationRequest {
            info.contentLength = size
            info.contentType = contentType.identifier
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = true
        }
        if let read = request.dataRequest {
            let start = read.currentOffset
            guard read.requestedOffset >= 0, start >= read.requestedOffset, start <= size else {
                request.finishLoading(with: URLError(.badServerResponse))
                return true
            }
            let length = min(Int64(read.requestedLength), size - read.requestedOffset)
            let end = read.requestsAllDataToEndOfResource ? size : read.requestedOffset + length
            var offset = start
            while offset < end && !request.isCancelled {
                let next = offset + min(256 * 1024, end - offset)
                read.respond(with: media.data[Int(offset)..<Int(next)])
                offset = next
            }
        }
        if !request.isCancelled { request.finishLoading() }
        return true
    }

    func thumbnail() async throws -> CGImage {
        defer { withExtendedLifetime(self) {} }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        return try await generator.image(at: .zero).image
    }
}

enum WebSharePhotoItem {
    case library(PHAsset)
    case picked(WebSharePickedItem)

    var mediaType: PHAssetMediaType {
        switch self {
        case .library(let asset): return asset.mediaType
        case .picked(let item): return item.kind == .video ? .video : .image
        }
    }
}
