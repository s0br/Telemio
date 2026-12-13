import Vision
import XCTest
@testable import LieToMe

final class FaceDetectorTests: XCTestCase {
    private let left = CGRect(x: 0, y: 0, width: 40, height: 10)
    private let right = CGRect(x: 100, y: 0, width: 40, height: 10)

    private func corners(_ rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
    }

    private func measurements(_ transform: CGAffineTransform = .identity) -> FaceMeasurements {
        func points(_ rect: CGRect) -> [CGPoint] {
            corners(rect).map { $0.applying(transform) }
        }
        return FaceMeasurements(leftEye: points(left), rightEye: points(right),
                                leftBrow: points(left.offsetBy(dx: 0, dy: 30)),
                                rightBrow: points(right.offsetBy(dx: 0, dy: 20)),
                                innerLips: points(CGRect(x: 40, y: -90, width: 60, height: 18)))
    }

    func testRatiosIgnoreRollTranslationScaleAndMirroring() {
        for scale in [1.0, 0.65, -2.0] {
            let transform = CGAffineTransform(translationX: 430, y: 32)
                .rotated(by: .pi / 5).scaledBy(x: scale, y: abs(scale))
            let metrics = measurements(transform)
            XCTAssertEqual(metrics.brow, 0.25, accuracy: 1e-6)
            XCTAssertEqual(metrics.eye, 0.10, accuracy: 1e-6)
            XCTAssertEqual(metrics.mouth, 0.18, accuracy: 1e-6)
        }
    }

    func testClosedCurvedMouthAndMissingBrow() {
        let metrics = FaceMeasurements(leftEye: corners(left), rightEye: corners(right),
                                       leftBrow: [], rightBrow: [],
                                       innerLips: [CGPoint(x: 40, y: -40), CGPoint(x: 70, y: -50),
                                                   CGPoint(x: 100, y: -40), CGPoint(x: 70, y: -50)])
        XCTAssertTrue(metrics.brow.isNaN)
        XCTAssertEqual(metrics.eye, 0.10, accuracy: 1e-6)
        XCTAssertEqual(metrics.mouth, 0, accuracy: 1e-6)
        XCTAssertEqual(metrics.quality(confidence: 1, yaw: 0, pitch: 0), 2.0 / 3, accuracy: 1e-6)
    }

    func testInvalidEyeSeparationInvalidatesAllRatios() {
        for group in [[], corners(left), Array(repeating: CGPoint(x: CGFloat.nan, y: 0), count: 4)] {
            let metrics = FaceMeasurements(leftEye: corners(left), rightEye: group,
                                           leftBrow: [], rightBrow: [], innerLips: corners(right))
            XCTAssertTrue(metrics.brow.isNaN && metrics.eye.isNaN && metrics.mouth.isNaN)
            XCTAssertEqual(metrics.quality(confidence: 1, yaw: 0, pitch: 0), 0)
        }
    }

    func testQualityPenalizesSmallAndObliqueFaces() {
        let full = measurements()
        let small = measurements(CGAffineTransform(scaleX: 0.15, y: 0.15))
        XCTAssertEqual(full.quality(confidence: 0.9, yaw: 0, pitch: 0), 0.9)
        XCTAssertLessThan(small.quality(confidence: 1, yaw: 0, pitch: 0), 0.5)
        XCTAssertLessThan(full.quality(confidence: 0.9, yaw: .pi / 3, pitch: 0), 0.5)
        XCTAssertEqual(full.quality(confidence: .nan, yaw: 0, pitch: 0), 0)
    }

    func testBlankFrameHasNoFaces() throws {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary]
        let status = CVPixelBufferCreate(nil, 512, 384, kCVPixelFormatType_32BGRA,
                                         options as CFDictionary, &buffer)
        if status != kCVReturnSuccess {
            XCTAssertEqual(CVPixelBufferCreate(nil, 512, 384, kCVPixelFormatType_32BGRA, nil, &buffer),
                           kCVReturnSuccess)
        }
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetDataSize(frame))
        CVPixelBufferUnlockBaseAddress(frame, [])
        XCTAssertTrue(try FaceDetector().detect(frame, orientation: .right).isEmpty)
        XCTAssertTrue(try FaceDetector(boxesOnly: true).detect(frame, orientation: .right).isEmpty)
    }

    func testSoftwareFallbackRequiresAgreementAndNeverEmitsApertureReadings() {
        let face = CGRect(x: 0.2, y: 0.25, width: 0.2, height: 0.2)
        let wrong = face.offsetBy(dx: 0.5, dy: 0)
        let detections = SoftwareFaceBoxes.confirmed([face, wrong, face], by: [face.offsetBy(dx: 0.015, dy: -0.01)])
        XCTAssertEqual(detections.map(\.box), [face])
        let engine = MotionEngine()
        for tick in 0..<50 {
            let result = engine.process(detections, at: Double(tick) / 10)
            XCTAssertEqual(result.frame.faces.count, 1)
            XCTAssertEqual(result.frame.faces.first?.id, 1)
            XCTAssertNil(result.frame.faces.first?.mouth)
            XCTAssertNil(result.frame.faces.first?.brow)
            XCTAssertNil(result.frame.faces.first?.eye)
            XCTAssertTrue(result.events.isEmpty)
        }
    }

    func testSoftwareOrientationMatchesTrackTransform() {
        let expected: [(CGImagePropertyOrientation, CGPoint)] = [
            (.up, CGPoint(x: 0.2, y: 0.3)), (.down, CGPoint(x: 0.8, y: 0.7)),
            (.left, CGPoint(x: 0.7, y: 0.2)), (.right, CGPoint(x: 0.3, y: 0.8)),
            (.upMirrored, CGPoint(x: 0.8, y: 0.3)), (.downMirrored, CGPoint(x: 0.2, y: 0.7)),
            (.leftMirrored, CGPoint(x: 0.7, y: 0.8)), (.rightMirrored, CGPoint(x: 0.3, y: 0.2))
        ]
        for (orientation, target) in expected {
            let result = CGPoint(x: 0.2, y: 0.3).applying(SoftwareFaceBoxes.upright(orientation))
            XCTAssertEqual(result.x, target.x, accuracy: 1e-6)
            XCTAssertEqual(result.y, target.y, accuracy: 1e-6)
        }
    }
}
