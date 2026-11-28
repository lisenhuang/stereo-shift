import AVFoundation
import VideoToolbox
import XCTest
@testable import StereoShift

final class WebStereoMediaTests: XCTestCase {
    private func movie(_ name: String, _ ext: String = "mp4") throws -> AVURLAsset {
        AVURLAsset(url: try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext)))
    }

    func testPackedAndOrdinaryImagesAndVideos() async throws {
        let video = try movie("live-preview-sbs")
        let auto = try await WebStereoMedia.videoLayout(video, filename: "IMG_1042.MOV", spatial: false, input: .auto)
        XCTAssertEqual(auto, .sideBySide)
        let frame = try await AVAssetImageGenerator(asset: video).image(at: .zero).image
        XCTAssertTrue(WebStereoMedia.matchesEyes(frame))
        let mono = try XCTUnwrap(frame.cropping(to: .init(x: 0, y: 0, width: 160, height: 96)))
        XCTAssertFalse(WebStereoMedia.matchesEyes(mono))
        let stills = PhotoWebShare(depthEstimator: DepthEstimator(), strength: 0.8, options: Stereo3DOptions())
        let autoImage = try await stills.previewImage(data: AppGalleryLibrary.jpegData(for: frame),
            filename: "IMG_1042.jpg", spatial: false, input: .auto)
        XCTAssertEqual(autoImage.width, frame.width)
        let monoImage = try await stills.previewImage(data: AppGalleryLibrary.jpegData(for: mono),
            filename: "IMG_1043.jpg", spatial: false, input: .auto)
        XCTAssertEqual(monoImage.width, mono.width * 2)
        let monoVideo = try movie("live-preview-portrait")
        let standard = try await WebStereoMedia.videoLayout(monoVideo, filename: "IMG_1043.mov", spatial: false, input: .auto)
        XCTAssertEqual(standard, .mono)
        let manual = try await WebStereoMedia.videoLayout(monoVideo, filename: "IMG_1043.mov", spatial: false, input: .sideBySide)
        XCTAssertEqual(manual, .sideBySide)

        let result = try await streamedFrame(video, layout: auto)
        XCTAssertEqual(result.width, frame.width)
        XCTAssertEqual(result.height, frame.height)
        XCTAssertTrue(WebStereoMedia.matchesEyes(result))
    }

    func testSpatialPhotoUsesTaggedEyeOrder() async throws {
        // The primary (first) image in this HEIC is the bright right eye.
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "web-stereo-photo", withExtension: "heic"))
        let data = try Data(contentsOf: url)
        let share = PhotoWebShare(depthEstimator: DepthEstimator(), strength: 1, options: Stereo3DOptions())
        let image = try await share.previewImage(data: data, filename: "IMG_0123.HEIC", spatial: true, input: .auto)
        XCTAssertEqual(image.width, 512)
        XCTAssertEqual(image.height, 192)
        var eyes: [UInt8] = [0, 0]
        eyes.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: 2, height: 1, bitsPerComponent: 8,
                bytesPerRow: 2, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 1))
        }
        XCTAssertGreaterThan(Int(eyes[1]) - Int(eyes[0]), 80)
    }

    func testMultiviewRecognizedFromVideoMetadata() async throws {
        let spatial = try movie("live-preview-stereo", "mov")
        let layout = try await WebStereoMedia.videoLayout(spatial, filename: "IMG_0032.MOV", spatial: false, input: .auto)
        guard case .spatial(let ids) = layout else { return XCTFail("Expected encoded eye layers") }
        XCTAssertEqual(ids.count, 2)
    }

    func testStreamSpatialVideo() async throws {
        try XCTSkipUnless(VTIsStereoMVHEVCDecodeSupported(), "Requires a multiview HEVC decoder")
        let spatial = try movie("live-preview-stereo", "mov")
        let layout = try await WebStereoMedia.videoLayout(spatial, filename: "IMG_0032.MOV", spatial: true, input: .auto)
        let result = try await streamedFrame(spatial, layout: layout)
        XCTAssertEqual(result.width, 256)
        XCTAssertEqual(result.height, 96)
    }

    private func streamedFrame(_ asset: AVAsset, layout: WebVideoLayout) async throws -> CGImage {
        let encoder = LiveWebEncoder()
        let producer = encoder.start(LiveWebVideo(asset: asset, layout: layout, strength: 0.8,
            options: Stereo3DOptions(), depthEstimator: DepthEstimator()))
        defer { producer.cancel() }
        var output = Data()
        for try await fragment in encoder.fragments {
            output.append(fragment)
            encoder.didSend(fragment.count)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try output.write(to: url)
        return try await AVAssetImageGenerator(asset: AVURLAsset(url: url)).image(at: .zero).image
    }
}
