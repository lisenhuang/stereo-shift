import Foundation

enum DepthModel: String, CaseIterable, Sendable {
    case depthAnythingV2SmallF16 = "DepthAnythingV2SmallF16"
    case depthAnythingV3Mono = "DepthAnythingV3Mono"

    var displayName: String {
        switch self {
        case .depthAnythingV2SmallF16:
            return "Depth Anything v2 Small F16"
        case .depthAnythingV3Mono:
            return "Depth Anything 3 Mono Large"
        }
    }

    var resourceNameCandidates: [String] {
        switch self {
        case .depthAnythingV2SmallF16:
            return [
                "DepthAnythingV2SmallF16",
                "DepthAnythingV2SmallFP16",
                "coreml-depth-anything-v2-small"
            ]
        case .depthAnythingV3Mono:
            return [rawValue]
        }
    }

    var isAvailableInBundle: Bool {
        let names = Set(resourceNameCandidates)

        for name in resourceNameCandidates {
            if Bundle.main.url(forResource: name, withExtension: "mlmodelc") != nil {
                return true
            }
            if Bundle.main.url(forResource: name, withExtension: "mlmodelc", subdirectory: "Resources") != nil {
                return true
            }
            if Bundle.main.url(forResource: name, withExtension: "mlpackage") != nil {
                return true
            }
            if Bundle.main.url(forResource: name, withExtension: "mlpackage", subdirectory: "Resources") != nil {
                return true
            }
        }

        guard let resourcesURL = Bundle.main.resourceURL,
              let enumerator = FileManager.default.enumerator(at: resourcesURL, includingPropertiesForKeys: nil) else {
            return false
        }

        while let url = enumerator.nextObject() as? URL {
            let ext = url.pathExtension
            guard ext == "mlmodelc" || ext == "mlpackage" else {
                continue
            }
            let name = url.deletingPathExtension().lastPathComponent
            if names.contains(name) {
                return true
            }
        }

        return false
    }
}

enum DepthQuality: Int, CaseIterable, Sendable {
    case fast = 280
    case quality = 518

    var shortSide: Int { rawValue }
}

enum StereoRenderEngine: String, CaseIterable, Sendable {
    case metal
    case cpu
    case ciKernel
}

enum StereoGenerationMethod: String, CaseIterable, Sendable {
    case stereoshift
    case serverLike
}

enum DepthTuning: String, CaseIterable, Sendable {
    case classic
    case enhanced
}

enum StereoViewSynthesis: String, CaseIterable, Sendable {
    case inverseWarp
    case forwardWarp
}

enum DepthRefinement: String, CaseIterable, Sendable {
    case none
    case guidedFilter
    case personMask
    case guidedFilterAndPersonMask
}

enum VideoDepthCadence: Int, CaseIterable, Sendable {
    case everyFrame = 1
    case every2Frames = 2
    case every4Frames = 4
}

enum StereoRenderProfile: String, CaseIterable, Sendable {
    case ultraFast
    case quality
}

struct Stereo3DOptions: Hashable, Sendable {
    var focusDotsEnabled = false
    // Keep using server-like generation (simple min/max depth normalize + integer pixel shifts).
    var generationMethod: StereoGenerationMethod = .serverLike
    var depthModel: DepthModel = .depthAnythingV2SmallF16
    // Live playback uses the smaller model and faster rendering profile.
    var renderProfile: StereoRenderProfile = .ultraFast
    var depthQuality: DepthQuality = .quality
    var renderEngine: StereoRenderEngine = .metal
    var depthTuning: DepthTuning = .classic
    var viewSynthesis: StereoViewSynthesis = .inverseWarp
    var depthRefinement: DepthRefinement = .none
    var videoDepthCadence: VideoDepthCadence = .everyFrame
    // 0 disables smoothing. 0.25-0.5 can reduce flicker but may lag on fast motion.
    var videoDepthSmoothing: Float = 0

    var forQualityExport: Self {
        var options = self
        options.depthModel = .depthAnythingV3Mono
        options.depthQuality = .quality
        options.renderEngine = .metal
        options.renderProfile = .quality
        options.videoDepthCadence = .everyFrame
        return options
    }
}
