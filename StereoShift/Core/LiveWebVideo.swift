import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// The phone publishes a session URL, never a URL for the original 2D file.
struct LiveWebVideo {
    let id = UUID()
    let asset: AVAsset
    let layout: WebVideoLayout
    let strength: Float
    let options: Stereo3DOptions
    let depthEstimator: DepthEstimator

    init(asset: AVAsset, layout: WebVideoLayout = .mono, strength: Float, options: Stereo3DOptions, depthEstimator: DepthEstimator) {
        self.asset = asset
        self.layout = layout
        self.strength = strength
        self.options = options
        self.depthEstimator = depthEstimator
    }

    init(sourceURL: URL, strength: Float, options: Stereo3DOptions, depthEstimator: DepthEstimator) {
        self.init(asset: AVURLAsset(url: sourceURL), strength: strength, options: options, depthEstimator: depthEstimator)
    }

    var path: String { "/live/" + id.uuidString + ".mp4" }
}

/// AVAssetWriter delivers the MP4 initialisation segment and successive media fragments
/// in playback order. The HTTP sender acknowledges bytes after the socket accepts them.
final class LiveWebEncoder: NSObject, AVAssetWriterDelegate {
    // Matches AVVideoProfileLevelH264Main41 below.
    static let videoCodec = "avc1.4d4029"
    private let pipe = AsyncThrowingStream<Data, Error>.makeStream()
    private let lock = NSLock()
    private var pendingBytes = 0
    var fragments: AsyncThrowingStream<Data, Error> { pipe.stream }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                     segmentType: AVAssetSegmentType) {
        lock.withLock { pendingBytes += data.count }
        pipe.continuation.yield(data)
    }

    func didSend(_ count: Int) {
        lock.withLock { pendingBytes -= count }
    }

    func start(_ source: LiveWebVideo, from startSeconds: Double = 0) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) { await self.produce(source, from: startSeconds) }
    }

    func produce(_ source: LiveWebVideo, from startSeconds: Double) async {
        do {
            try Task.checkCancellation()
            try await encode(source, from: startSeconds)
            pipe.continuation.finish()
        } catch {
            pipe.continuation.finish(throwing: error)
        }
    }

    static func eyeSize(for orientedSize: CGSize) -> CGSize {
        VideoProcessor.processingSize(for: orientedSize, maxDimension: 1280, maxShortDimension: 720)
    }

    private func encode(_ source: LiveWebVideo, from startSeconds: Double) async throws {
        let asset = source.asset
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StereoPipelineError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let (naturalSize, transform, fps) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let bounds = CGRect(origin: .zero, size: naturalSize).applying(transform)
        guard duration.seconds.isFinite, duration.seconds > 0, bounds.width > 0, bounds.height > 0 else {
            throw StereoPipelineError.mediaDecodingFailed
        }
        // Scale the reader's frames before depth estimation, without a separate 720p encode.
        let packed = source.layout == .sideBySide
        let eyeBounds = CGSize(width: packed ? bounds.width / 2 : bounds.width, height: bounds.height)
        let size = Self.eyeSize(for: eyeBounds)
        let frameRate = min(fps.isFinite && fps > 0 ? Double(fps) : 24, 24)
        guard startSeconds.isFinite, startSeconds >= 0, startSeconds < duration.seconds else {
            throw StereoPipelineError.mediaDecodingFailed
        }
        let sourceStart = CMTime(seconds: startSeconds, preferredTimescale: 60000)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: sourceStart, end: duration)
        let videoOutput: AVAssetReaderOutput
        if case let .spatial(layerIDs) = source.layout {
            guard VTIsStereoMVHEVCDecodeSupported() else { throw StereoPipelineError.spatialPlaybackUnavailable }
            videoOutput = SpatialMediaConverter.makeLayerReaderOutput(track: track, layerIDs: layerIDs)
        } else {
            let renderSize = CGSize(width: packed ? size.width * 2 : size.width, height: size.height)
            let upright = transform.concatenating(.init(translationX: -bounds.minX, y: -bounds.minY))
            let scaled = upright.concatenating(.init(scaleX: renderSize.width / bounds.width, y: renderSize.height / bounds.height))
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            output.videoComposition = VideoProcessor.videoComposition(track: track, duration: duration,
                frameRate: frameRate, renderSize: renderSize, transform: scaled)
            output.alwaysCopiesSampleData = false
            videoOutput = output
        }
        guard reader.canAdd(videoOutput) else { throw StereoPipelineError.readerSetupFailed }
        reader.add(videoOutput)

        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        writer.delegate = self
        let width = Int(size.width) * 2
        let height = StereoFocusDots.outputHeight(width: width, height: Int(size.height), enabled: !packed && source.options.focusDotsEnabled)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_000_000, AVVideoAllowFrameReorderingKey: false,
                AVVideoExpectedSourceFrameRateKey: frameRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264Main41,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int(frameRate.rounded())),
                AVVideoMaxKeyFrameIntervalDurationKey: 1
            ]
        ])
        videoInput.preferredMediaChunkDuration = CMTime(value: 1, timescale: 2)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw StereoPipelineError.writerSetupFailed }
        writer.add(videoInput)

        var audio: (output: AVAssetReaderAudioMixOutput, input: AVAssetWriterInput)?
        if let track = try await asset.loadTracks(withMediaType: .audio).first {
            let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
            ])
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ])
            input.preferredMediaChunkDuration = CMTime(value: 1, timescale: 2)
            input.expectsMediaDataInRealTime = true
            guard reader.canAdd(output), writer.canAdd(input) else { throw StereoPipelineError.writerSetupFailed }
            reader.add(output)
            writer.add(input)
            audio = (output, input)
        }

        try Task.checkCancellation()
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard reader.startReading() else { throw reader.error ?? StereoPipelineError.readerSetupFailed }
        guard writer.startWriting() else { throw writer.error ?? StereoPipelineError.writerSetupFailed }
        writer.startSession(atSourceTime: .zero)

        // The depth model can be shared with the phone UI. Each viewer gets its own renderer and temporal history.
        let renderer = StereoRenderer(depthEstimator: source.depthEstimator)
        let temporal = StereoRenderer.VideoTemporalSession()
        let depth = LiveVideoDepth(estimator: source.depthEstimator, options: source.options)
        defer { Task { await depth.cancel() } }
        let clock = ContinuousClock()
        let start = clock.now
        var nextSpatialTime = startSeconds
        let frameStep = 1 / frameRate
        var videoDone = false
        var audioDone = audio == nil
        var videoTime = CMTime.zero
        var audioTime = CMTime.zero
        while !videoDone || !audioDone {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? StereoPipelineError.exportFailed }
            guard reader.status != .failed else { throw reader.error ?? StereoPipelineError.mediaDecodingFailed }
            if lock.withLock({ pendingBytes > 1_000_000 }) {
                try await Task.sleep(for: .milliseconds(30))
                continue
            }
            var advanced = false
            if !videoDone, videoInput.isReadyForMoreMediaData {
                if let sample = videoOutput.copyNextSampleBuffer() {
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    videoTime = pts
                    if case .spatial = source.layout {
                        // Tagged buffers arrive at the native capture rate; the composition handles this for flat inputs.
                        if pts.seconds + 0.0001 < nextSpatialTime { continue }
                        nextSpatialTime = (floor(pts.seconds * frameRate + 0.001) + 1) / frameRate
                    }
                    // The browser may eagerly read the entire HTTP response. Stay just ahead of playback.
                    try await clock.sleep(until: start.advanced(by: .seconds(max(0, pts.seconds - startSeconds - 2))))
                    let remaining = CMTimeSubtract(duration, pts)
                    let sbs: CVPixelBuffer
                    switch source.layout {
                    case .spatial:
                        guard let buffers = sample.taggedBuffers else { throw StereoPipelineError.spatialViewsUnavailable }
                        sbs = try SpatialMediaConverter.previewFrame(from: buffers, transform: transform,
                            focusDotsEnabled: source.options.focusDotsEnabled, targetSize: size)
                    case .sideBySide:
                        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { throw StereoPipelineError.mediaDecodingFailed }
                        sbs = pixels
                    case .mono:
                        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { throw StereoPipelineError.mediaDecodingFailed }
                        let map = try await depth.map(for: pixels)
                        let stereo = try renderer.makeLiveVideoFrame(from: pixels, rawDepth: map, strength: source.strength,
                                                                    options: source.options, session: temporal)
                        sbs = try StereoFocusDots.addingIfEnabled(to: stereo, enabled: source.options.focusDotsEnabled)
                    }
                    let inputDuration = CMSampleBufferGetDuration(sample)
                    let step = inputDuration.isNumeric && inputDuration > .zero
                        ? inputDuration : CMTime(seconds: frameStep, preferredTimescale: 60_000)
                    let timed = try Self.videoSample(sbs, at: pts - sourceStart, duration: CMTimeMinimum(step, remaining))
                    guard videoInput.append(timed) else { throw writer.error ?? StereoPipelineError.writerAppendFailed }
                } else {
                    videoInput.markAsFinished()
                    videoDone = true
                }
                advanced = true
            }
            // MP4 fragments need both tracks. One audio buffer per picture leaves audio
            // seconds behind on low-frame-rate videos and can hold the first fragment until EOF.
            if let audio {
                while !audioDone, audio.input.isReadyForMoreMediaData, videoDone || audioTime <= videoTime {
                    try Task.checkCancellation()
                    advanced = true
                    guard let sample = audio.output.copyNextSampleBuffer() else {
                        audio.input.markAsFinished()
                        audioDone = true
                        break
                    }
                    let timed = sourceStart == .zero ? sample : try Self.rebasePCM(sample, from: sourceStart)
                    guard audio.input.append(timed) else { throw writer.error ?? StereoPipelineError.writerAppendFailed }
                    audioTime = CMSampleBufferGetPresentationTimeStamp(sample) + CMSampleBufferGetDuration(sample)
                }
            }
            if !advanced { try await Task.sleep(for: .milliseconds(4)) }
        }
        guard reader.status == .completed else { throw reader.error ?? StereoPipelineError.mediaDecodingFailed }
        writer.endSession(atSourceTime: duration - sourceStart)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? StereoPipelineError.exportFailed }
    }

    // MSE reads the fragment decode times directly. An AVAssetWriter session offset
    // alone leaves those times on the original clock even when AVPlayer reports a zero-based asset.
    private static func rebasePCM(_ sample: CMSampleBuffer, from start: CMTime) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else {
            throw StereoPipelineError.mediaDecodingFailed
        }
        timing.presentationTimeStamp = timing.presentationTimeStamp - start
        if timing.decodeTimeStamp.isNumeric { timing.decodeTimeStamp = timing.decodeTimeStamp - start }
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &result) == noErr, let result else {
            throw StereoPipelineError.writerAppendFailed
        }
        return result
    }

    // A pixel-buffer adaptor only records the PTS. After a dropped frame the writer can
    // otherwise reuse the previous frame's long duration for the final picture.
    private static func videoSample(_ pixels: CVPixelBuffer, at pts: CMTime, duration: CMTime) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                           formatDescriptionOut: &format) == noErr, let format else {
            throw StereoPipelineError.writerSetupFailed
        }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else {
            throw StereoPipelineError.writerAppendFailed
        }
        return sample
    }
}

// Keep one depth prediction in flight. Each new colour frame can use the latest map
// while the model works, without building an inference backlog or freezing motion.
private actor LiveVideoDepth {
    let estimator: DepthEstimator
    let options: Stereo3DOptions
    private var latest: RawDepthMap?
    private var refresh: Task<Void, Never>?
    private var frameIndex = 0

    init(estimator: DepthEstimator, options: Stereo3DOptions) {
        self.estimator = estimator
        self.options = options
    }

    func map(for frame: CVPixelBuffer) async throws -> RawDepthMap {
        defer { frameIndex += 1 }
        guard let latest else {
            let first = try await estimator.predictRawDepth(pixelBuffer: frame, model: options.depthModel, quality: options.depthQuality)
            try Task.checkCancellation()
            self.latest = first
            return first
        }
        if refresh == nil && frameIndex.isMultiple(of: options.videoDepthCadence.rawValue) {
            refresh = Task {
                defer { refresh = nil }
                if let prediction = try? await estimator.predictRawDepth(pixelBuffer: frame, model: options.depthModel, quality: options.depthQuality),
                   !Task.isCancelled {
                    self.latest = options.videoDepthSmoothing > 0
                        ? VideoProcessor.blendRawDepth(previous: latest, current: prediction, alpha: options.videoDepthSmoothing)
                        : prediction
                }
            }
        }
        return latest
    }

    func cancel() { refresh?.cancel() }
}
