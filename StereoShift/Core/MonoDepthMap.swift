import CoreML
import CoreVideo
import Foundation

enum MonoDepthMap {
    /// DA3 Mono produces positive relative distance. Stereo disparity is proportional to 1 / distance.
    /// The pinned Core ML graph has a single Float16 plane and the same input and output resolution.
    static func inverseDepth(from array: MLMultiArray, content: CGRect) throws -> CVPixelBuffer {
        let shape = array.shape.map(\.intValue)
        guard shape.count == 3, shape[0] == 1, shape[1] > 0, shape[2] > 0 else {
            throw StereoPipelineError.invalidDepthArrayShape
        }
        guard array.dataType == .float16 else { throw StereoPipelineError.unsupportedModelOutput }
        let height = shape[1], width = shape[2]
        let region = content.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !region.isNull, !region.isEmpty else { throw StereoPipelineError.invalidDepthArrayShape }

        let output = try PixelBufferUtilities.makePixelBuffer(width: width, height: height,
                                                              pixelFormat: kCVPixelFormatType_OneComponent16Half)
        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let base = CVPixelBufferGetBaseAddress(output) else { throw StereoPipelineError.pixelBufferBaseAddressUnavailable }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(output)

        try array.withUnsafeBytes { bytes in
            let input = bytes.bindMemory(to: UInt16.self)
            let strides = array.strides.map(\.intValue)
            let rowStride = strides[1], columnStride = strides[2]
            func distance(_ x: Int, _ y: Int) -> Float {
                Float(Float16(bitPattern: input[y * rowStride + x * columnStride]))
            }

            // A robust near distance prevents a single extreme pixel flattening the entire photo.
            // Sample the real image only. Duplicated edge pixels in the padding would bias the scale.
            var sample: [Float] = []
            let step = max(1, Int(sqrt(region.width * region.height / 4096)))
            for y in stride(from: Int(region.minY), to: Int(region.maxY), by: step) {
                for x in stride(from: Int(region.minX), to: Int(region.maxX), by: step) {
                    let z = distance(x, y)
                    if z.isFinite && z > 0 { sample.append(z) }
                }
            }
            guard !sample.isEmpty else { throw StereoPipelineError.unsupportedModelOutput }
            sample.sort()
            let near = sample[(sample.count - 1) / 1000]

            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    let z = distance(x, y)
                    let disparity: Float = z.isFinite && z > 0 ? min(1, near / z) : 0
                    row[x] = Float16(disparity).bitPattern
                }
            }
        }
        return output
    }
}
