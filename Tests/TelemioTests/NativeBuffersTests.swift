import AVFoundation
import XCTest
@testable import Telemio

final class NativeBuffersTests: XCTestCase {
    private func makeBuffer(width: Int = 18, height: Int = 10, fullRange: Bool = false) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let format = fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, nil, &result), kCVReturnSuccess)
        return try XCTUnwrap(result)
    }

    private func fill(_ image: CVPixelBuffer, y: UInt8, cb: UInt8 = 128, cr: UInt8 = 128) throws {
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        for plane in 0...1 {
            let ptr = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, plane)).assumingMemoryBound(to: UInt8.self)
            let pitch = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            for row in 0..<CVPixelBufferGetHeightOfPlane(image, plane) {
                let bytes = ptr.advanced(by: pitch * row)
                for col in 0..<CVPixelBufferGetWidthOfPlane(image, plane) {
                    if plane == 0 { bytes[col] = y }
                    else { bytes[col * 2] = cb; bytes[col * 2 + 1] = cr }
                }
            }
        }
    }

    func testNativeSparseSamplesHonorMatrixRangeAndPaddedStrides() throws {
        for full in [false, true] {
            let image = try makeBuffer(fullRange: full)
            try fill(image, y: 128, cb: 172, cr: 72)
            let y = full ? 128.0 : 112.0 * 255 / 219
            let scale = full ? 1.0 : 255.0 / 224
            let matrices = [(kCVImageBufferYCbCrMatrix_ITU_R_601_4, 0.299, 0.114),
                            (kCVImageBufferYCbCrMatrix_ITU_R_709_2, 0.2126, 0.0722),
                            (kCVImageBufferYCbCrMatrix_ITU_R_2020, 0.2627, 0.0593)]
            for (matrix, kr, kb) in matrices {
                CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
                let sampler = try XCTUnwrap(PixelBufferSampler(image, requireMatrix: true))
                let value = sampler.bgr(x: 17, y: 9)
                XCTAssertEqual(sampler.luma(x: 17, y: 9), Int(y.rounded()))
                let b = y + 2 * (1 - kb) * 44 * scale
                let r = y - 2 * (1 - kr) * 56 * scale
                let g = (y - kr * r - kb * b) / (1 - kr - kb)
                XCTAssertEqual(Double(value.x), b, accuracy: 1)
                XCTAssertEqual(Double(value.y), g, accuracy: 1)
                XCTAssertEqual(Double(value.z), r, accuracy: 1)
            }
        }
    }

    func testNativeFingerprintsHandleUntaggedAndUnknownMatricesAndDetectCuts() throws {
        let image = try makeBuffer()
        try fill(image, y: 128, cb: 172, cr: 72)
        CVBufferRemoveAttachment(image, kCVImageBufferYCbCrMatrixKey)
        XCTAssertNil(PixelBufferSampler(image, requireMatrix: true))
        let untagged = try XCTUnwrap(FrameFingerprint(image, orientation: .up))
        CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        let tagged = try XCTUnwrap(FrameFingerprint(image, orientation: .up))
        XCTAssertEqual(untagged.samples, tagged.samples)
        CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, "unsupported" as CFString, .shouldPropagate)
        XCTAssertNil(PixelBufferSampler(image))
        XCTAssertNil(FrameFingerprint(image, orientation: .up))
        CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        try fill(image, y: 16)
        let black = try XCTUnwrap(FrameFingerprint(image, orientation: .up))
        try fill(image, y: 235)
        let white = try XCTUnwrap(FrameFingerprint(image, orientation: .up))
        XCTAssertEqual(black.samples, Array(repeating: SIMD3<UInt8>(repeating: 0), count: 96))
        XCTAssertEqual(white.samples, Array(repeating: SIMD3<UInt8>(repeating: 255), count: 96))
        XCTAssertTrue(black.isDiscontinuous(from: white))
        XCTAssertFalse(white.isDiscontinuous(from: white))
    }

    func testNativeQueueAccountsForChromaAndPadding() throws {
        let image = try makeBuffer(width: 3072, height: 1536)
        let size = (0...1).reduce(0) {
            $0 + CVPixelBufferGetBytesPerRowOfPlane(image, $1) * CVPixelBufferGetHeightOfPlane(image, $1)
        }
        let budget = RecordedDetectorPipeline.frameBudget(for: image, requested: 48)
        let footprint = max(size, CVPixelBufferGetDataSize(image))
        XCTAssertEqual(PixelBufferSampler.byteFootprint(of: image), footprint)
        XCTAssertEqual(budget, 64 * 1024 * 1024 / footprint)
        XCTAssertLessThan(budget, 64 * 1024 * 1024 / (CVPixelBufferGetBytesPerRowOfPlane(image, 0) * 1536))
        XCTAssertEqual(RecordedDetectorPipeline.frameBudget(for: image, requested: 1), 1)
    }

    func testNativeBenchmarkIsRestrictedToOneShotMeasurements() throws {
        let data = try JSONEncoder().encode(ReviewOptions())
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        raw["preferNativeVideo"] = true
        let saved = try JSONDecoder().decode(ReviewOptions.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertFalse(saved.configuration().nativeVideo)
        XCTAssertEqual(saved.device, .automatic)
        XCTAssertEqual(saved.configuration().stage1ComputePreference, ReviewOptions().configuration().stage1ComputePreference)
        XCTAssertTrue(try MetricsCommand.Options(["clip.mov", "--native-video"]).nativeVideo)
        XCTAssertFalse(try MetricsCommand.Options(["clip.mov"]).nativeVideo)
        XCTAssertThrowsError(try MetricsCommand.Options(["clip.mov", "--native-video", "--native-video"]))
    }

    func testFloatDownmixMatchesEqualWeightAcrossLayoutsAndTails() throws {
        for channels in [1, 2, 3, 6, 32] {
            let tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
            for interleaved in [true, false] {
                let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                           interleaved: interleaved, channelLayout: layout)
                for count in [1, 17, 513, 1024] {
                    let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
                    input.frameLength = input.frameCapacity
                    let samples = try XCTUnwrap(input.floatChannelData)
                    var expected = [Float]()
                    for i in 0..<count {
                        var sum: Float = 0
                        for c in 0..<channels {
                            let sample = Float((13 * i + 17 * c) % 127 - 63) / 64
                            samples[interleaved ? 0 : c][interleaved ? i * channels + c : i] = sample
                            sum += sample
                        }
                        expected.append(sum * (1 / Float(channels)))
                    }
                    let output = try XCTUnwrap(LivePCMConverter().convert(input, at: 0.5))
                    XCTAssertEqual(output.time, 0.5)
                    XCTAssertEqual(output.samples, expected)
                }
            }
        }
    }
}
