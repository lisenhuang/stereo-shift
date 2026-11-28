import AVFoundation
import XCTest
@testable import StereoShift

final class LiveWebVideoTests: XCTestCase {
    func test720pPerEyeFitsOrientedSourceWithoutUpscaling() {
        let cases: [(CGSize, CGSize)] = [
            (.init(width: 3840, height: 2160), .init(width: 1280, height: 720)),
            (.init(width: 2160, height: 3840), .init(width: 720, height: 1280)),
            (.init(width: 4032, height: 3024), .init(width: 960, height: 720)),
            (.init(width: 2160, height: 2160), .init(width: 720, height: 720)),
            (.init(width: 3840, height: 1080), .init(width: 1280, height: 360)),
            (.init(width: 640, height: 360), .init(width: 640, height: 360))
        ]
        for (source, expected) in cases {
            XCTAssertEqual(LiveWebEncoder.eyeSize(for: source), expected)
        }
    }

    func testLiveStereoUsesCurrentColourAndOppositeEyeOffsetsWithReusedDepth() throws {
        let width = 240, height = 80
        let depth = try PixelBufferUtilities.makePixelBuffer(width: width, height: height,
                                                           pixelFormat: kCVPixelFormatType_OneComponent16Half)
        CVPixelBufferLockBaseAddress(depth, [])
        let depthBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(depth))
        for y in 0..<height {
            let row = depthBase.advanced(by: y * CVPixelBufferGetBytesPerRow(depth)).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width { row[x] = Float16(y < height / 2 ? 1 : 0).bitPattern }
        }
        CVPixelBufferUnlockBaseAddress(depth, [])
        let map = RawDepthMap(depth: depth, contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                              originalWidth: width, originalHeight: height)
        let renderer = StereoRenderer(depthEstimator: DepthEstimator())
        let session = StereoRenderer.VideoTemporalSession()
        for center in [64, 161] {
            let colour = try PixelBufferUtilities.makePixelBuffer(width: width, height: height, pixelFormat: kCVPixelFormatType_32BGRA)
            CVPixelBufferLockBaseAddress(colour, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(colour))
            for y in 0..<height {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(colour)).assumingMemoryBound(to: UInt32.self)
                for x in 0..<width { row[x] = abs(x - center) <= 4 ? 0xffffffff : 0xff000000 }
            }
            CVPixelBufferUnlockBaseAddress(colour, [])
            let pair = try renderer.makeLiveVideoFrame(from: colour, rawDepth: map, strength: 1.5,
                                                        options: Stereo3DOptions(), session: session)
            CVPixelBufferLockBaseAddress(pair, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pair, .readOnly) }
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(pair))
            for y in [16, 64] {
                let row = pixels.advanced(by: y * CVPixelBufferGetBytesPerRow(pair)).assumingMemoryBound(to: UInt8.self)
                let centers = try [0, width].map { eye -> Double in
                    let stripe = (0..<width).filter { row[(eye + $0) * 4 + 1] > 120 }
                    XCTAssertTrue((8...10).contains(stripe.count), "The live preview lost the stripe in one eye")
                    let first = try XCTUnwrap(stripe.first), last = try XCTUnwrap(stripe.last)
                    return Double(first + last) / 2
                }
                XCTAssertEqual((centers[0] + centers[1]) / 2, Double(center), accuracy: 1)
                if y < height / 2 { XCTAssertGreaterThan(centers[0], centers[1]) }
                else { XCTAssertLessThan(centers[0], centers[1]) }
            }
        }
    }

    func testSeekProducesJustTheRequestedTailWithAudioOnAZeroBasedClock() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-preview-portrait", withExtension: "mp4"))
        let encoder = LiveWebEncoder()
        let source = LiveWebVideo(asset: AVURLAsset(url: fixture), layout: .sideBySide, strength: 0.8,
                                  options: Stereo3DOptions(), depthEstimator: DepthEstimator())
        let producer = encoder.start(source, from: 9.375)
        defer { producer.cancel() }
        var bytes = Data()
        for try await segment in encoder.fragments {
            bytes.append(segment)
            encoder.didSend(segment.count)
        }
        // A browser uses the tfdt box directly. AVAssetReader can hide a nonzero fragment
        // decode time by applying the movie edit list when it reads the same bytes.
        let tfdt = try XCTUnwrap(bytes.range(of: Data("tfdt".utf8)))
        let version = bytes[tfdt.upperBound]
        let timeStart = tfdt.upperBound + 4
        let timeEnd = timeStart + (version == 1 ? 8 : 4)
        XCTAssertLessThanOrEqual(timeEnd, bytes.endIndex)
        let decodeTime = bytes[timeStart..<timeEnd].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        // The first 600 Hz video sample can start a frame after a fractional seek.
        XCTAssertLessThan(decodeTime, 100)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try bytes.write(to: url)
        let tail = AVURLAsset(url: url)
        let length = try await tail.load(.duration)
        XCTAssertEqual(length.seconds, 14 - 9.375, accuracy: 0.15)
        for type in [AVMediaType.video, .audio] {
            let tracks = try await tail.loadTracks(withMediaType: type)
            let track = try XCTUnwrap(tracks.first)
            let reader = try AVAssetReader(asset: tail)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            let first = try XCTUnwrap(output.copyNextSampleBuffer())
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(first).seconds, 0, accuracy: 0.15)
            reader.cancelReading()
        }
    }

    func testStreamCarriesUprightStereoVideoAndAudio() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-preview-portrait", withExtension: "mp4"))
        var options = Stereo3DOptions()
        options.focusDotsEnabled = false
        let source = LiveWebVideo(sourceURL: url, strength: 0.8, options: options, depthEstimator: DepthEstimator())
        let encoder = LiveWebEncoder()
        let start = ContinuousClock.now
        let task = encoder.start(source)
        defer { task.cancel() }

        // Reassemble the same fragments the browser receives and inspect the actual tracks.
        var bytes = Data()
        var count = 0
        var firstMediaTime: ContinuousClock.Instant?
        for try await fragment in encoder.fragments {
            if count == 0 { XCTAssertNotNil(fragment.range(of: Data("ftyp".utf8))) }
            if count == 1 { firstMediaTime = .now }
            bytes.append(fragment)
            encoder.didSend(fragment.count)
            count += 1
        }
        XCTAssertGreaterThan(count, 2)
        let firstMedia = try XCTUnwrap(firstMediaTime)
        let streamingTime = firstMedia.duration(to: .now)
        XCTAssertGreaterThan(streamingTime, .milliseconds(500), "Media should arrive progressively")
        print("Live Web Share, 14-second clip: first media after \(start.duration(to: firstMedia)), remaining stream in \(streamingTime)")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        try bytes.write(to: output)
        let asset = AVURLAsset(url: output)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let videoTrack = try XCTUnwrap(tracks.first)
        let size = try await videoTrack.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 192, height: 144))
        // Every picture in this moving fixture differs. Timestamps alone also count repeated colour frames.
        let reader = try AVAssetReader(asset: asset)
        let pictures = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(pictures)
        XCTAssertTrue(reader.startReading())
        var previous: [Int] = []
        var movingPictures = 0
        var sampleCount = 0
        while let sample = pictures.copyNextSampleBuffer() {
            let pixels = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            var values: [Int] = []
            for y in stride(from: 4, to: CVPixelBufferGetHeight(pixels), by: 8) {
                for x in stride(from: 4, to: CVPixelBufferGetWidth(pixels) / 2, by: 8) {
                    let i = y * CVPixelBufferGetBytesPerRow(pixels) + x * 4
                    values.append(Int(base[i]) + Int(base[i + 1]) + Int(base[i + 2]))
                }
            }
            let difference = zip(values, previous).reduce(0) { $0 + abs($1.0 - $1.1) }
            if difference > 6 * values.count { movingPictures += 1 }
            previous = values
            sampleCount += 1
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(sampleCount, 112)
        XCTAssertGreaterThan(movingPictures, 105)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1)
        let length = try await asset.load(.duration)
        XCTAssertEqual(length.seconds, 14, accuracy: 0.3)
    }

    @MainActor
    func testAuthenticatedLiveOnlyHTTPShare() async throws {
        let movie = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "live-preview-portrait", withExtension: "mp4"))
        let source = LiveWebVideo(sourceURL: movie, strength: 0.8, options: Stereo3DOptions(), depthEstimator: DepthEstimator())

        // Exercise the real loopback listener used by the public connector without publishing a URL.
        let listening = expectation(description: "Origin listener ready")
        var endpoint: (port: UInt16, key: String)?
        let server = GalleryWebServer(runTunnel: { port, key, _ in
            await MainActor.run {
                endpoint = (port, key)
                listening.fulfill()
            }
            try await Task.sleep(for: .seconds(180))
        }, localAddress: { nil })
        server.updateWebShareAccess(true)
        server.shareLiveVideo(source)
        XCTAssertEqual(server.publicLink, .off)
        server.enablePublicLink()
        defer { server.stop() }
        await fulfillment(of: [listening], timeout: 10)
        let origin = try XCTUnwrap(endpoint)
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(origin.port)"))
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        let client = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { client.invalidateAndCancel() }
        var cookie: String?
        func request(_ path: String, method: String = "GET") async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: path, relativeTo: base)))
            request.httpMethod = method
            request.setValue(origin.key, forHTTPHeaderField: "X-StereoShift-Origin")
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            let (data, response) = try await client.data(for: request)
            return (data, try XCTUnwrap(response as? HTTPURLResponse))
        }

        let (_, locked) = try await request(source.path)
        XCTAssertEqual(locked.statusCode, 302)
        let (_, login) = try await request("/session-auth?pin=" + server.accessPIN)
        XCTAssertEqual(login.statusCode, 303)
        cookie = try XCTUnwrap(login.value(forHTTPHeaderField: "Set-Cookie")?.components(separatedBy: ";").first)
        let (list, _) = try await request("/api/items")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: list) as? [String: Any])
        XCTAssertEqual(payload["liveVideoPath"] as? String, source.path)
        XCTAssertEqual(payload["liveOnly"] as? Bool, true)
        XCTAssertEqual((payload["items"] as? [Any])?.count, 0)
        let (_, info) = try await request(source.path, method: "HEAD")
        XCTAssertEqual(info.mimeType, "video/mp4")
        // Switch while the first conversion is still producing, using the same authenticated viewer.
        // Its canceled response must not tear down the replacement or the sharing session.
        var firstRequest = URLRequest(url: try XCTUnwrap(URL(string: source.path, relativeTo: base)))
        firstRequest.setValue(origin.key, forHTTPHeaderField: "X-StereoShift-Origin")
        firstRequest.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (inFlight, _) = try await client.bytes(for: firstRequest)
        var iterator = inFlight.makeAsyncIterator()
        let firstByte = try await iterator.next()
        XCTAssertNotNil(firstByte)
        let (replacement, replacementResponse) = try await request(source.path + "?start=12")
        XCTAssertEqual(replacementResponse.statusCode, 200)
        XCTAssertNotNil(replacement.range(of: Data("moof".utf8)))
        XCTAssertTrue(server.isRunning)
        let (_, stillListing) = try await request("/api/items")
        XCTAssertEqual(stillListing.statusCode, 200)
        let (bytes, response) = try await request(source.path)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertTrue(response.value(forHTTPHeaderField: "Content-Type")?.contains("mp4a.40.2") == true)
        XCTAssertNotNil(bytes.range(of: Data("ftyp".utf8)))
        XCTAssertNotNil(bytes.range(of: Data("moof".utf8)))
        let silentAsset = AVMutableComposition()
        let silentTrack = try XCTUnwrap(silentAsset.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let tracks = try await source.asset.loadTracks(withMediaType: .video)
        try silentTrack.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600)),
                                        of: XCTUnwrap(tracks.first), at: .zero)
        let silent = LiveWebVideo(asset: silentAsset, strength: source.strength, options: source.options,
                                  depthEstimator: source.depthEstimator)
        server.shareLiveVideo(silent)
        let (silentBytes, silentResponse) = try await request(silent.path)
        XCTAssertEqual(silentResponse.value(forHTTPHeaderField: "Content-Type"), "video/mp4; codecs=\"\(LiveWebEncoder.videoCodec)\"")
        XCTAssertNotNil(silentBytes.range(of: Data("moof".utf8)))
        server.resetAccessPIN()
        let (_, expired) = try await request(source.path)
        XCTAssertEqual(expired.statusCode, 302)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    @MainActor
    func testFreeAccountCannotStartLiveShare() {
        let server = GalleryWebServer(runTunnel: { _, _, _ in }, localAddress: { nil })
        let video = LiveWebVideo(sourceURL: URL(fileURLWithPath: "/unused"), strength: 1,
                                 options: Stereo3DOptions(), depthEstimator: DepthEstimator())
        server.shareLiveVideo(video)
        XCTAssertFalse(server.isRunning)
        XCTAssertFalse(server.isSharingLiveVideo)
        server.updateWebShareAccess(true)
        server.shareLiveVideo(video)
        XCTAssertTrue(server.isRunning)
        XCTAssertTrue(server.isSharingLiveVideo)
        server.removeLiveVideo()
        XCTAssertFalse(server.isRunning)
        server.startGallery()
        defer { server.stop() }
        server.shareLiveVideo(video)
        server.removeLiveVideo()
        XCTAssertTrue(server.isRunning)
        XCTAssertFalse(server.isSharingLiveVideo)
    }
}
