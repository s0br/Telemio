import ImageIO
import simd
import Vision
import XCTest
@testable import Telemio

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

    func testCoreMLKabschHeadPoseExactIdentityAndRotations() {
        func syntheticCloud(yawDeg: Double, pitchDeg: Double, rollDeg: Double, cropAngleRad: Double) -> [(Float, Float, Float)] {
            // Vision sign convention: +yaw = turn toward viewer's right (+X), +pitch = chin down (-Y forward), +roll = CCW.
            let y = yawDeg * .pi / 180
            let p = pitchDeg * .pi / 180
            let r = rollDeg * .pi / 180
            let ry = simd_double3x3(columns: (SIMD3(cos(y), 0, -sin(y)), SIMD3(0, 1, 0), SIMD3(sin(y), 0, cos(y))))
            let rx = simd_double3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, cos(p), sin(p)), SIMD3(0, -sin(p), cos(p))))
            let rz = simd_double3x3(columns: (SIMD3(cos(r), sin(r), 0), SIMD3(-sin(r), cos(r), 0), SIMD3(0, 0, 1)))
            let rot = ry * rx * rz
            let cosA = cos(cropAngleRad), sinA = sin(cropAngleRad)
            var cloud = Array(repeating: (Float(128), Float(128), Float(0)), count: 478)
            for entry in CoreMLFaceEngine.canonicalProcrustes {
                let q = rot * (entry.point * 6.0)
                // Upright (+X right, +Y up, +Z toward viewer) -> top-down image (ix = q.x, iy = -q.y, cz = -q.z)
                // -> inverse crop rotation by -cropAngleRad into crop space.
                let ix = q.x, iy = -q.y, cz = -q.z
                let cx = cosA * ix + sinA * iy + 128.0
                let cy = -sinA * ix + cosA * iy + 128.0
                cloud[entry.index] = (Float(cx), Float(cy), Float(cz))
            }
            return cloud
        }

        let cases: [(Double, Double, Double, Double)] = [
            (0, 0, 0, 0),
            (25, 0, 0, 0),
            (-18, 0, 0, 0.2),
            (0, 20, 0, 0),
            (0, -15, 0, -0.15),
            (0, 0, -18, 0.3),
            (15, 10, -12, 0.25),
        ]
        for (yaw, pitch, roll, cropAngle) in cases {
            let pose = CoreMLFaceEngine.estimateHeadPose(
                cropPoints: syntheticCloud(yawDeg: yaw, pitchDeg: pitch, rollDeg: roll, cropAngleRad: cropAngle),
                cropAngleRad: cropAngle
            )
            XCTAssertEqual(pose.yawDeg, yaw, accuracy: 0.25, "yaw mismatch for \(yaw),\(pitch),\(roll)")
            XCTAssertEqual(pose.pitchDeg, pitch, accuracy: 0.25, "pitch mismatch for \(yaw),\(pitch),\(roll)")
            XCTAssertEqual(pose.rollDeg, roll, accuracy: 0.25, "roll mismatch for \(yaw),\(pitch),\(roll)")
        }
    }

    func testCoreMLBlankNV12AndDeviceCheckFixture() throws {
        guard CoreMLFaceEngine.isAvailable, let engine = CoreMLFaceEngine(computeUnits: .cpuAndNeuralEngine) else {
            throw XCTSkip("CoreML models unavailable in this test environment")
        }
        var nv12: CVPixelBuffer?
        let opts = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary]
        XCTAssertEqual(
            CVPixelBufferCreate(nil, 640, 384, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, opts as CFDictionary, &nv12),
            kCVReturnSuccess
        )
        let blank = try XCTUnwrap(nv12)
        CVPixelBufferLockBaseAddress(blank, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(blank, 0), 16, CVPixelBufferGetBytesPerRowOfPlane(blank, 0) * 384)
        memset(CVPixelBufferGetBaseAddressOfPlane(blank, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(blank, 1) * 192)
        CVPixelBufferUnlockBaseAddress(blank, [])
        XCTAssertTrue(try engine.detect(blank, orientation: .up).isEmpty)
        XCTAssertTrue(try engine.detect(blank, orientation: .right).isEmpty)

        // Verify DeviceCheck.png fixture detects a full 76-point face with valid geometry.
        let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Assets/DeviceCheck.png")
        if FileManager.default.fileExists(atPath: fixture.path),
           let src = CGImageSourceCreateWithURL(fixture as CFURL, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            let faces = try engine.detect(cg)
            XCTAssertFalse(faces.isEmpty, "CoreMLFaceEngine should detect the face in DeviceCheck.png")
            if let first = faces.first {
                XCTAssertEqual(first.points.count, 76)
                XCTAssertTrue(first.brow.isFinite && first.eye.isFinite && first.mouth.isFinite)
                XCTAssertNotNil(first.geometry?.yaw)
                XCTAssertNotNil(first.geometry?.pitch)
                XCTAssertNotNil(first.geometry?.roll)
            }
        }
    }
}
