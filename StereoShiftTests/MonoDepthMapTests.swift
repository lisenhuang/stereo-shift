import CoreML
import CoreVideo
import XCTest
@testable import StereoShift

final class MonoDepthMapTests: XCTestCase {
    func testNearDistanceSetsDisparityScaleWithoutPaddingOrInvalidSamples() throws {
        let values: [Float] = [0.01, 0.01, 0.01, 0.01, 2, 4, 8, .infinity, 2, 4, 8, 0]
        let array = try MLMultiArray(shape: [1, 3, 4], dataType: .float16)
        for (index, z) in values.enumerated() { array[index] = NSNumber(value: z) }
        let result = try MonoDepthMap.inverseDepth(from: array, content: CGRect(x: 0, y: 1, width: 4, height: 2))

        XCTAssertEqual(CVPixelBufferGetPixelFormatType(result), kCVPixelFormatType_OneComponent16Half)
        CVPixelBufferLockBaseAddress(result, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(result, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(result))
        for y in 1...2 {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(result)).assumingMemoryBound(to: UInt16.self)
            XCTAssertEqual((0..<4).map { Float(Float16(bitPattern: row[$0])) }, [1, 0.5, 0.25, 0])
        }
    }

    func testBundledV3RunsOnPortraitAndLandscapeFrames() async throws {
        let estimator = DepthEstimator()
        let options = Stereo3DOptions().forQualityExport
        XCTAssertEqual(options.depthModel, .depthAnythingV3Mono)
        XCTAssertTrue(options.depthModel.isAvailableInBundle)
        for (width, height) in [(192, 128), (128, 192)] {
            let image = try PixelBufferUtilities.makePixelBuffer(width: width, height: height, pixelFormat: kCVPixelFormatType_32BGRA)
            CVPixelBufferLockBaseAddress(image, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
            for y in 0..<height {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(image)).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width {
                    row[4 * x] = UInt8(y)
                    row[4 * x + 1] = UInt8(x)
                    row[4 * x + 2] = x < width / 2 ? 32 : 192
                    row[4 * x + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(image, [])

            let depth = try await estimator.predictRawDepth(pixelBuffer: image, model: options.depthModel, quality: .quality)
            XCTAssertEqual(CVPixelBufferGetWidth(depth.depth), 504)
            XCTAssertEqual(CVPixelBufferGetHeight(depth.depth), 504)
            XCTAssertEqual(depth.contentRect.width / depth.contentRect.height, CGFloat(width) / CGFloat(height), accuracy: 0.01)

            let stereo = try StereoRenderer(depthEstimator: estimator).makeSBS(from: image, rawDepth: depth, strength: 0.8, options: options)
            XCTAssertEqual(CVPixelBufferGetWidth(stereo), width * 2)
            XCTAssertEqual(CVPixelBufferGetHeight(stereo), height)
        }
    }
}
