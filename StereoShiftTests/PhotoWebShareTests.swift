import AVFoundation
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers
import os
import XCTest
@testable import StereoShift

final class PhotoWebShareTests: XCTestCase {
    private func share() -> PhotoWebShare {
        PhotoWebShare(depthEstimator: DepthEstimator(), strength: 0.8, options: Stereo3DOptions())
    }

    func testLibraryRequiresFullOrLimitedConsent() {
        for denied in [PHAuthorizationStatus.notDetermined, .denied, .restricted] {
            XCTAssertFalse(PhotoWebShare.permitsBrowsing(denied))
        }
        XCTAssertTrue(PhotoWebShare.permitsBrowsing(.limited))
        XCTAssertTrue(PhotoWebShare.permitsBrowsing(.authorized))
    }

    func testPackedPreviewBoundsEachEyeAndKeepsSmallerSources() {
        let limit = PhotoWebShare.previewEyeLimit
        XCTAssertEqual(PhotoWebShare.previewPixelLimit(for: CGSize(width: 6000, height: 2000), eyeLimit: limit, packed: true), 4096)
        XCTAssertEqual(PhotoWebShare.previewPixelLimit(for: CGSize(width: 3000, height: 4000), eyeLimit: limit, packed: true), 2048)
        XCTAssertEqual(PhotoWebShare.previewPixelLimit(for: CGSize(width: 3000, height: 2000), eyeLimit: limit, packed: true), 3000)
    }

    func testPortraitCameraHEICProducesOrientedStereoPreview() async throws {
        let width = 4032, height = 3024
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(UIColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(UIColor.orange.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width / 3, height: height / 2))
        let photo = try XCTUnwrap(context.makeImage())
        let bytes = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, photo, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let preview = try await share().previewImage(data: bytes as Data, filename: "IMG_0123.HEIC", spatial: false, input: .auto)
        XCTAssertEqual(preview.width, 3072)
        XCTAssertEqual(preview.height, 2048)
    }

    @MainActor
    func testBothWebSourcesStayIndependentAndRespectPhotosAccess() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-preview-portrait", withExtension: "mp4"))
        let frame = try await AVAssetImageGenerator(asset: AVURLAsset(url: url)).image(at: .zero).image
        let jpeg = try AppGalleryLibrary.jpegData(for: frame)
        let imageURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        try jpeg.write(to: imageURL)
        defer { try? FileManager.default.removeItem(at: imageURL) }
        let saved = try await AppGalleryLibrary().saveMedia(at: imageURL, type: .image)
        defer {
            try? FileManager.default.removeItem(at: saved.url)
            if let thumbnail = saved.thumbnailURL { try? FileManager.default.removeItem(at: thumbnail) }
        }
        let library = share()
        let ready = expectation(description: "Loopback listener")
        var port: UInt16 = 0
        var originKey = ""
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let server = GalleryWebServer(runTunnel: { newPort, key, _ in
            await MainActor.run { port = newPort; originKey = key; ready.fulfill() }
            while !Task.isCancelled { try await Task.sleep(for: .seconds(60)) }
        }, localAddress: { nil }, photoPreferences: defaults)
        server.startGallery(photos: library)
        XCTAssertFalse(server.isRunning)
        XCTAssertFalse(server.supportsPhotoSharing)
        server.enablePublicLink()
        XCTAssertEqual(server.publicLink, .off)
        server.updateWebShareAccess(true)
        server.startGallery(photos: library)
        XCTAssertEqual(server.publicLink, .off)
        server.enablePublicLink()
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: 10)
        let configuration = URLSessionConfiguration.ephemeral
        // Simulators may run the full-quality depth model on CPU before a fragment arrives.
        configuration.timeoutIntervalForRequest = 180
        let client = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { client.invalidateAndCancel() }
        var cookie: String?
        func get(_ path: String, _ method: String = "GET") async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)" + path)))
            request.httpMethod = method
            request.httpShouldHandleCookies = false
            request.setValue(originKey, forHTTPHeaderField: "X-StereoShift-Origin")
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            let (data, response) = try await client.data(for: request)
            return (data, try XCTUnwrap(response as? HTTPURLResponse))
        }
        let (_, locked) = try await get("/api/items")
        XCTAssertEqual(locked.statusCode, 302)
        let (_, login) = try await get("/session-auth?pin=" + server.accessPIN)
        cookie = try XCTUnwrap(login.value(forHTTPHeaderField: "Set-Cookie")?.components(separatedBy: ";").first)
        func page(_ source: String) async throws -> [String: Any] {
            let (data, response) = try await get("/api/items?source=" + source)
            XCTAssertEqual(response.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let originalPIN = server.accessPIN
        server.updateWebShareAccess(nil)
        XCTAssertTrue(server.isRunning)
        let (_, withheld) = try await get("/api/items")
        XCTAssertEqual(withheld.statusCode, 503)
        server.updateWebShareAccess(true)
        XCTAssertEqual(server.accessPIN, originalPIN)
        let (_, resumed) = try await get("/api/items")
        XCTAssertEqual(resumed.statusCode, 200)
        XCTAssertFalse(server.isSharingPhotos)
        let (galleryOnly, _) = try await get("/?source=photos")
        XCTAssertTrue(String(decoding: galleryOnly, as: UTF8.self).contains("aria-label=\"Media source\" hidden"))
        let (_, unshared) = try await get("/api/photos-access", "HEAD")
        XCTAssertEqual(unshared.statusCode, 204)
        for path in ["/api/items?source=photos", "/photos/media/" + UUID().uuidString, "/photos/thumb/" + UUID().uuidString] {
            let (_, blocked) = try await get(path)
            XCTAssertEqual(blocked.statusCode, 403)
        }
        let initialGallery = try await page("gallery")
        XCTAssertEqual(initialGallery["offersPhotos"] as? Bool, false)
        server.setPhotoSharing(true)
        let (_, shared) = try await get("/api/photos-access", "HEAD")
        XCTAssertEqual(shared.statusCode, 200)
        let (html, _) = try await get("/?source=photos")
        let pageHTML = String(decoding: html, as: UTF8.self)
        XCTAssertTrue(pageHTML.contains("href=\"/?source=photos\" aria-current=\"page\""))
        XCTAssertTrue(pageHTML.contains("href=\"/\""))
        let gallery = try await page("gallery")
        XCTAssertEqual(gallery["photos"] as? Bool, false)
        XCTAssertEqual(gallery["offersPhotos"] as? Bool, true)
        let entries = try XCTUnwrap(gallery["items"] as? [[String: Any]])
        let savedItem = try XCTUnwrap(entries.first { $0["id"] as? String == saved.id })
        let largeURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "web-resolution-1440p", withExtension: "mp4"))
        let galleryMovie = try await AppGalleryLibrary().saveMedia(at: largeURL, type: .video)
        defer {
            try? FileManager.default.removeItem(at: galleryMovie.url)
            if let thumbnail = galleryMovie.thumbnailURL { try? FileManager.default.removeItem(at: thumbnail) }
        }
        let galleryVideos = try await page("gallery&kind=video")
        let videos = try XCTUnwrap(galleryVideos["items"] as? [[String: Any]])
        XCTAssertTrue(videos.allSatisfy { $0["type"] as? String == "video" })
        let savedMoviePath = try XCTUnwrap(videos.first { $0["id"] as? String == galleryMovie.id }?["mediaPath"] as? String)
        let (originalMovie, _) = try await get(savedMoviePath)
        XCTAssertEqual(originalMovie, try Data(contentsOf: galleryMovie.url))
        let (limitedMovie, _) = try await get(savedMoviePath + "?resolution=720")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        try limitedMovie.write(to: output)
        let decoded = try await AVAssetImageGenerator(asset: AVURLAsset(url: output)).image(at: .zero).image
        XCTAssertEqual(decoded.width, 1440)
        XCTAssertEqual(decoded.height, 810)
        let filteredGallery = try await page("gallery&kind=image")
        XCTAssertTrue((filteredGallery["items"] as? [[String: Any]])?.contains { $0["id"] as? String == saved.id } == true)
        let savedPath = try XCTUnwrap(savedItem["mediaPath"] as? String)
        let (savedBytes, _) = try await get(savedPath)
        XCTAssertNotNil(UIImage(data: savedBytes))

        let (compactBytes, compactResponse) = try await get(savedPath + "?preview=compact")
        XCTAssertEqual(compactResponse.mimeType, "image/jpeg")
        let compactImage = try XCTUnwrap(UIImage(data: compactBytes)?.cgImage)
        XCTAssertLessThanOrEqual(max(compactImage.width, compactImage.height), 1280)
        XCTAssertEqual(Double(compactImage.width) / Double(compactImage.height),
                       Double(frame.width) / Double(frame.height), accuracy: 0.01)

        func verifyGalleryHEIC(_ input: URL) async throws -> Data {
            let entry = try await AppGalleryLibrary().saveMedia(at: input, type: .image)
            defer {
                try? FileManager.default.removeItem(at: entry.url)
                if let cover = entry.thumbnailURL { try? FileManager.default.removeItem(at: cover) }
            }
            let path = "/media/" + entry.id
            let (_, head) = try await get(path, "HEAD")
            XCTAssertEqual(head.mimeType, "image/jpeg")
            let (bytes, response) = try await get(path)
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(response.mimeType, "image/jpeg")
            let decoded = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(decoded) as String?, UTType.jpeg.identifier)
            return bytes
        }
        let stereoHEIC = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "web-stereo-photo", withExtension: "heic"))
        let stereoPreview = try await verifyGalleryHEIC(stereoHEIC)
        XCTAssertEqual(UIImage(data: stereoPreview)?.cgImage?.width, 512)

        // The locked album is outside PhotoKit's fetch results. Supply the same HEIC and
        // movie representations a picker would vend without granting library access.
        let hiddenPhoto = PhotosPickerItem(itemIdentifier: UUID().uuidString)
        let hiddenMovie = PhotosPickerItem(itemIdentifier: UUID().uuidString)
        let oldPickerDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("WebSharePicker")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPickerDirectory.path))
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let picks = try PreparedWebPhotoSelection(picks: [hiddenPhoto, hiddenMovie], existing: []) { pick in
            let isPhoto = pick == hiddenPhoto
            return WebSharePickedItem(pickerItem: pick, kind: isPhoto ? .image : .video) {
                loads.withLock { $0 += 1 }
                return try WebSharePickedMedia(reading: isPhoto ? stereoHEIC : url)
            }
        }
        XCTAssertTrue(picks.libraryIDs.isEmpty)
        server.setSharedPhotoIDs(picks.libraryIDs, picked: picks.items)
        let restricted = try await page("photos")
        let picked = try XCTUnwrap(restricted["items"] as? [[String: Any]])
        XCTAssertEqual(picked.compactMap { $0["type"] as? String }, ["image", "video"])
        let secondPage = try await page("photos&offset=1&limit=1")
        XCTAssertEqual((secondPage["items"] as? [[String: Any]])?.first?["type"] as? String, "video")
        let hiddenPath = try XCTUnwrap(picked[0]["mediaPath"] as? String)
        let hiddenThumbnail = try XCTUnwrap(picked[0]["thumbnailPath"] as? String)
        let moviePath = try XCTUnwrap(picked[1]["mediaPath"] as? String)
        XCTAssertEqual(loads.withLock { $0 }, 0, "Selecting and listing items must not read their media")
        let (hiddenPreview, hiddenResponse) = try await get(hiddenPath)
        XCTAssertEqual(hiddenResponse.statusCode, 200)
        XCTAssertEqual(UIImage(data: hiddenPreview)?.cgImage?.width, 512)
        let (thumbnail, _) = try await get(hiddenThumbnail)
        XCTAssertNotNil(UIImage(data: thumbnail))
        let (_, movieHead) = try await get(moviePath, "HEAD")
        XCTAssertEqual(movieHead.mimeType, "video/mp4")
        XCTAssertNil(picked[1]["duration"])
        let fixtureDuration = try await AVURLAsset(url: url).load(.duration).seconds
        let (fragments, videoResponse) = try await get(moviePath + "?resolution=1080&start=" + String(max(0, fixtureDuration - 2)))
        XCTAssertTrue(videoResponse.value(forHTTPHeaderField: "Content-Type")?.contains(WebVideoResolution.p1080.encoding.codec) == true)
        XCTAssertNotNil(videoResponse.value(forHTTPHeaderField: "X-Video-Duration"))
        XCTAssertEqual(videoResponse.statusCode, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPickerDirectory.path))
        XCTAssertNotNil(fragments.range(of: Data("moof".utf8)))
        let imagePage = try await page("photos&kind=image")
        XCTAssertEqual((imagePage["items"] as? [[String: Any]])?.compactMap { $0["mediaPath"] as? String }, [hiddenPath])
        let fromPreferences = GalleryWebServer(runTunnel: { _, _, _ in }, localAddress: { nil }, photoPreferences: defaults)
        XCTAssertEqual(fromPreferences.sharedPhotoIDs, [])
        XCTAssertTrue(fromPreferences.pickedPhotoItems.isEmpty)
        fromPreferences.updateWebShareAccess(true)
        fromPreferences.setSharedPhotoIDs([], picked: picks.items)
        let pendingLifetime = fromPreferences.pickerLifetime
        fromPreferences.updateWebShareAccess(false)
        XCTAssertNotEqual(fromPreferences.pickerLifetime, pendingLifetime)
        XCTAssertTrue(fromPreferences.pickedPhotoItems.isEmpty)
        let edited = try PreparedWebPhotoSelection(picks: [hiddenMovie], existing: picks.items) { _ in
            XCTFail("An unchanged picker result should reuse its session selection")
            throw StereoPipelineError.photoPickerDataUnavailable
        }
        XCTAssertEqual(edited.items.first?.id, picks.items[1].id)
        server.setSharedPhotoIDs(edited.libraryIDs, picked: edited.items)
        for path in [hiddenPath, hiddenThumbnail] {
            let (_, removed) = try await get(path)
            XCTAssertEqual(removed.statusCode, 404)
        }
        server.setPhotoSharing(false)
        server.setPhotoSharing(true)
        let (_, expiredMovie) = try await get(moviePath, "HEAD")
        XCTAssertTrue([403, 404].contains(expiredMovie.statusCode))
        server.setSharedPhotoIDs(nil)
        let (_, allExcludesPicked) = try await get(hiddenPath)
        XCTAssertTrue([403, 404].contains(allExcludesPicked.statusCode))

        if library.isAvailable {
            let system = try await page("photos")
            XCTAssertEqual(system["photos"] as? Bool, true)
            let assets = try XCTUnwrap(system["items"] as? [[String: Any]])
            for kind in ["image", "video"] {
                let filtered = try await page("photos&kind=" + kind + "&limit=1")
                let kinds = try XCTUnwrap(filtered["items"] as? [[String: Any]]).compactMap { $0["type"] as? String }
                XCTAssertEqual(kinds, [kind])
            }
            let filename = ProcessInfo.processInfo.environment["STEREOSHIFT_TEST_CAMERA_FILENAME"]
            let photo = try XCTUnwrap(assets.first { entry in
                guard entry["type"] as? String == "image" else { return false }
                guard let filename else { return true }
                guard let path = entry["mediaPath"] as? String, let id = UUID(uuidString: (path as NSString).lastPathComponent),
                      let asset = library.item(id) else { return false }
                return PHAssetResource.assetResources(for: asset).contains { $0.originalFilename == filename }
            })
            let photoPath = try XCTUnwrap(photo["mediaPath"] as? String)
            XCTAssertTrue(photoPath.hasPrefix("/photos/media/"))
            let (preview, photoResponse) = try await get(photoPath + "?layout=auto")
            XCTAssertEqual(photoResponse.statusCode, 200)
            XCTAssertEqual(photoResponse.mimeType, "image/jpeg")
            let browser = WKWebView()
            let dimensions = try await browser.callAsyncJavaScript("""
                const img = new Image();
                img.src = 'data:image/jpeg;base64,' + bytes;
                await img.decode();
                return [img.naturalWidth,img.naturalHeight];
                """, arguments: ["bytes": preview.base64EncodedString()], in: nil, contentWorld: .page)
            let size = try XCTUnwrap(dimensions as? [Int])
            XCTAssertGreaterThan(size[0], 0)
            if let filename {
                print("Camera fixture \(filename): HTTP \(photoResponse.statusCode), \(preview.count) bytes, decoded \(size), spatial=\(photo["spatial"] ?? false)")
            }
            if filename != nil {
                let compact = try await get(photoPath + "?layout=auto&preview=compact")
                let small = try XCTUnwrap(UIImage(data: compact.0)?.cgImage)
                XCTAssertLessThan(small.width, size[0])
                let assetID = try XCTUnwrap(UUID(uuidString: (photoPath as NSString).lastPathComponent))
                let asset = try XCTUnwrap(library.item(assetID))
                let original = try XCTUnwrap(PHAssetResource.assetResources(for: asset).first { $0.type == .photo })
                if let format = UTType(original.uniformTypeIdentifier), format == .heic || format == .heif {
                    // Exercise older imports with a mismatched extension as well as the Photos route.
                    let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
                    defer { try? FileManager.default.removeItem(at: input) }
                    try await PHAssetResourceManager.default().writeData(for: original, toFile: input, options: nil)
                    let fromGallery = try await verifyGalleryHEIC(input)
                    XCTAssertEqual(UIImage(data: fromGallery)?.cgImage?.width, size[0])
                }
            }
            let video = try XCTUnwrap(assets.first { $0["type"] as? String == "video" })
            let videoPath = try XCTUnwrap(video["mediaPath"] as? String)
            let id = try XCTUnwrap(UUID(uuidString: (photoPath as NSString).lastPathComponent))
            let local = try XCTUnwrap(library.item(id)?.localIdentifier)
            // A picker-only choice must stay temporary if PhotoKit can now read its identifier.
            let newlyVisiblePick = PhotosPickerItem(itemIdentifier: local)
            let temporary = WebSharePickedItem(pickerItem: newlyVisiblePick, kind: .image, loadMedia: picks.items[0].loadMedia)
            let reselected = try PreparedWebPhotoSelection(picks: [PhotosPickerItem(itemIdentifier: local)], existing: [temporary])
            XCTAssertEqual(reselected.items.map(\.id), [temporary.id])
            XCTAssertTrue(reselected.libraryIDs.isEmpty)
            server.setSharedPhotoIDs([local])
            server.setPhotoSharing(false)
            for path in [photoPath, try XCTUnwrap(photo["thumbnailPath"] as? String), videoPath] {
                let (_, blocked) = try await get(path)
                XCTAssertEqual(blocked.statusCode, 403)
            }
            let (_, galleryStillAvailable) = try await get(savedPath)
            XCTAssertEqual(galleryStillAvailable.statusCode, 200)
            server.setPhotoSharing(true)
            let selection = try await page("photos")
            let selected = try XCTUnwrap(selection["items"] as? [[String: Any]])
            XCTAssertEqual(selected.compactMap { $0["mediaPath"] as? String }, [photoPath])
            let (_, unavailable) = try await get(videoPath, "HEAD")
            XCTAssertEqual(unavailable.statusCode, 404)
            let reopened = GalleryWebServer(runTunnel: { _, _, _ in }, localAddress: { nil }, photoPreferences: defaults)
            XCTAssertEqual(reopened.sharedPhotoIDs, [local])
            XCTAssertFalse(reopened.isSharingPhotos)
            server.setSharedPhotoIDs([])
            let empty = try await page("photos")
            XCTAssertEqual((empty["items"] as? [[String: Any]])?.count, 0)
            let (_, removed) = try await get(photoPath)
            XCTAssertEqual(removed.statusCode, 404)
            server.setSharedPhotoIDs(nil)
            let duration = try XCTUnwrap(video["duration"] as? Double)
            XCTAssertGreaterThan(duration, 0)
            let (movie, paid) = try await get(videoPath + "?start=" + String(max(0, duration - 3)))
            XCTAssertEqual(paid.mimeType, "video/mp4")
            XCTAssertNotNil(movie.range(of: Data("moof".utf8)))
        } else {
            let (_, denied) = try await get("/api/items?source=photos")
            XCTAssertEqual(denied.statusCode, 403)
            let (_, savedResponse) = try await get(savedPath)
            XCTAssertEqual(savedResponse.statusCode, 200)
        }
        server.resetAccessPIN()
        let (_, expired) = try await get("/api/items?source=photos")
        XCTAssertEqual(expired.statusCode, 302)
        server.updateWebShareAccess(false)
        XCTAssertFalse(server.isRunning)
        XCTAssertNil(server.hostAddress)
        XCTAssertEqual(server.publicLink, .off)
        do {
            _ = try await get(savedPath)
            XCTFail("The old URL served a response after access ended")
        } catch is URLError {}

        server.updateWebShareAccess(true)
        server.startGallery(photos: library)
        XCTAssertTrue(server.isRunning)
        XCTAssertFalse(server.isSharingPhotos)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
