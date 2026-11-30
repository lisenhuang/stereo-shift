import AVFoundation
import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// The picker lends us its URL only for the import callback. Own a protected copy
// until this selection and any in-flight request using it have been released.
final class WebSharePickedFile: Transferable, @unchecked Sendable {
    let url: URL
    let originalName: String
    let kind: GalleryMediaType

    static let directory = Result<URL, Error> {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("WebSharePicker", isDirectory: true)
        if manager.fileExists(atPath: directory.path) { try manager.removeItem(at: directory) }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.complete])
        return directory
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try WebSharePickedFile(copying: received.file, kind: .image)
        }
        FileRepresentation(importedContentType: .movie) { received in
            try WebSharePickedFile(copying: received.file, kind: .video)
        }
    }

    init(copying source: URL, kind: GalleryMediaType) throws {
        let destination = try Self.directory.get().appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(source.pathExtension)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        self.url = destination
        self.originalName = source.lastPathComponent
        self.kind = kind
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

struct WebSharePickedItem {
    let id = UUID()
    let pickerItem: PhotosPickerItem
    let file: WebSharePickedFile
    let duration: Double?

    init(pickerItem: PhotosPickerItem, file: WebSharePickedFile) async throws {
        self.pickerItem = pickerItem
        self.file = file
        if file.kind == .video {
            let time = try await AVURLAsset(url: file.url).load(.duration).seconds
            duration = time.isFinite ? time : nil
        } else {
            duration = nil
        }
    }

    func thumbnail() async throws -> CGImage {
        if file.kind == .video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 320)
            return try await generator.image(at: .zero).image
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 320]
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
        else { throw StereoPipelineError.photoDecodingFailed }
        return image
    }
}

enum WebSharePhotoItem {
    case library(PHAsset)
    case picked(WebSharePickedItem)

    var mediaType: PHAssetMediaType {
        switch self {
        case .library(let asset): return asset.mediaType
        case .picked(let item): return item.file.kind == .video ? .video : .image
        }
    }
}
