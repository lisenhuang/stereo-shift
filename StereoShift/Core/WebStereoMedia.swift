import AVFoundation
import CoreGraphics

enum WebStereoInput: String {
    case auto, mono, sideBySide
}

enum WebVideoLayout: Equatable {
    case mono, sideBySide, spatial(layerIDs: [Int])
}

enum WebStereoMedia {
    static func hasSBSName(_ filename: String) -> Bool {
        let name = (filename.lowercased() as NSString).deletingPathExtension
        let words = name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if words.contains("sbs") || words.contains("fsbs") || words.contains("hsbs") || words.joined(separator: "-").contains("side-by-side") {
            return true
        }
        return ["stereoshift-photo-", "stereoshift-video-", "stereoshift-spatial-video-", "stereoshift-camera-"].contains { name.hasPrefix($0) }
    }

    // Match textured regions across the two halves, allowing horizontal stereo disparity.
    // A wide frame, two blank halves or matching letterbox bars are insufficient evidence.
    static func matchesEyes(_ image: CGImage) -> Bool {
        guard image.width >= 64, image.height >= 24 else { return false }
        let width = 128, height = 48
        var gray = [UInt8](repeating: 0, count: width * height)
        let drawn = gray.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        var textured = 0, matched = 0
        var rows = Set<Int>(), columns = Set<Int>()
        for row in 0..<4 {
            for column in 0..<5 {
                let origin = (4 + row * 11) * width + 5 + column * 11
                var horizontalDetail = 0
                for y in 0..<8 {
                    for x in 0..<8 {
                        let i = origin + y * width + x
                        horizontalDetail += abs(Int(gray[i + 1]) - Int(gray[i]))
                    }
                }
                guard horizontalDetail >= 64 * 5 else { continue }
                textured += 1
                var best = Int.max
                for shift in -4...4 {
                    var difference = 0
                    for y in 0..<8 {
                        for x in 0..<8 {
                            let i = origin + y * width + x
                            difference += abs(Int(gray[i]) - Int(gray[i + 64 + shift]))
                        }
                    }
                    best = min(best, difference)
                }
                if best < min(64 * 14, horizontalDetail * 3 / 4) {
                    matched += 1
                    rows.insert(row)
                    columns.insert(column)
                }
            }
        }
        return matched >= 6 && matched * 5 >= textured * 4 && rows.count >= 2 && columns.count >= 3
    }

    static func videoLayout(_ asset: AVAsset, filename: String, spatial: Bool, input: WebStereoInput) async throws -> WebVideoLayout {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw StereoPipelineError.noVideoTrack }
        for description in try await track.load(.formatDescriptions) {
            if let collections = description.tagCollections {
                let ids = collections.flatMap { $0 }.compactMap { $0.value(onlyIfMatching: .videoLayerID) }.map(Int.init)
                if Set(ids).count == 2 { return .spatial(layerIDs: Array(Set(ids)).sorted()) }
            }
            if #available(iOS 18, *),
               let packing = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_ViewPackingKind) as? String,
               packing == kCMFormatDescriptionViewPackingKind_SideBySide as String { return .sideBySide }
        }
        guard !spatial else { throw StereoPipelineError.spatialViewsUnavailable }
        if input == .mono { return .mono }
        if input == .sideBySide || hasSBSName(filename) { return .sideBySide }

        let length = try await asset.load(.duration).seconds
        guard length.isFinite, length > 0 else { throw StereoPipelineError.mediaDecodingFailed }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        // Sample near the start so a long or cloud-backed clip can begin previewing promptly.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.12, preferredTimescale: 600)
        for seconds in [min(length * 0.2, 0.3), min(length * 0.7, 1.5)] {
            try Task.checkCancellation()
            guard let frame = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image,
                  matchesEyes(frame) else { return .mono }
        }
        return .sideBySide
    }
}
