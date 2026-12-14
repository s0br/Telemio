import XCTest
import Vision
@testable import Telemio

final class PostureTests: XCTestCase {
    private let landscape = CGSize(width: 1280, height: 640)
    private let shoulders: [PostureSample.Joint: CGPoint] = [
        .leftShoulder: CGPoint(x: 0.6, y: 0.7), .rightShoulder: CGPoint(x: 0.4, y: 0.5)
    ]

    private func face(_ id: Int, x: CGFloat = 0.5) -> FaceSample {
        FaceSample(id: id, box: CGRect(x: x - 0.066, y: 0.1, width: 0.132, height: 0.294),
                   points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
    }

    func testTiltUsesOrientedPixelAspectAndScreenDirection() throws {
        let pose = try XCTUnwrap(PostureSample(time: 1, track: nil, joints: shoulders, size: landscape))
        XCTAssertEqual(try XCTUnwrap(pose.shoulderTilt), 26.56505, accuracy: 0.0001)
        let mirror = shoulders.mapValues { CGPoint(x: 1 - $0.x, y: $0.y) }
        let mirrored = PostureSample(time: 2, track: nil, joints: mirror, size: landscape)
        XCTAssertEqual(try XCTUnwrap(mirrored?.shoulderTilt), -26.56505, accuracy: 0.0001)
        let portrait = PostureSample(time: 3, track: nil, joints: shoulders, size: CGSize(width: 640, height: 1280))
        XCTAssertEqual(try XCTUnwrap(portrait?.shoulderTilt), 63.43495, accuracy: 0.0001)
        let small = PostureSample(time: 3, track: nil, joints: shoulders, size: CGSize(width: 100, height: 50))
        XCTAssertNil(small?.shoulderTilt)
    }

    func testMissingPointsDontCreatePhantomLimbsOrAngles() throws {
        XCTAssertEqual(PostureDetector.upright(CGPoint(x: 0.5, y: 0.75), confidence: 0.9),
                       CGPoint(x: 0.5, y: 0.25))
        XCTAssertNil(PostureDetector.upright(.zero, confidence: 0.05))
        XCTAssertNil(PostureDetector.upright(CGPoint(x: 1.1, y: 0), confidence: 1))
        XCTAssertNil(PostureDetector.upright(.zero, confidence: .nan))
        var partial = shoulders
        partial[.rightShoulder] = CGPoint(x: CGFloat.nan, y: 0.6)
        partial[.leftWrist] = CGPoint(x: 0.4, y: 0.5)
        XCTAssertNil(PostureSample(time: 0, track: nil, joints: partial, size: landscape))
        partial[.leftElbow] = CGPoint(x: 0.5, y: 0.7)
        partial[.rightElbow] = CGPoint(x: 0.3, y: 0.7)
        let pose = try XCTUnwrap(PostureSample(time: 0, track: nil, joints: partial, size: landscape))
        XCTAssertNil(pose.shoulderTilt)
        XCTAssertNotNil(pose.joints[.leftWrist])
        XCTAssertNil(pose.joints[.rightElbow])
    }

    func testOnlyUniqueNoseFaceOverlapAttachesTrack() {
        let a = PostureDetector.Body(nose: CGPoint(x: 0.5, y: 0.25), joints: shoulders)
        let b = PostureDetector.Body(nose: nil, joints: shoulders)
        let faces = [face(9, x: 0.1), face(42)]
        let result = PostureDetector.associate([a, b], faces: faces, at: 0, size: landscape)
        XCTAssertEqual(result.map(\.track), [42, nil])
        let overlap = PostureDetector.associate([a], faces: faces + [face(3)], at: 0, size: landscape)
        XCTAssertEqual(overlap.map(\.track), [nil])
        let duplicated = PostureDetector.associate([a, a], faces: faces, at: 0, size: landscape)
        XCTAssertEqual(duplicated.map(\.track), [nil, nil])
    }

    func testThrottlesAndDropsStalePosesOnLayoutChangesAndCuts() {
        let detector = PostureDetector()
        var calls = 0
        func scan(_ t: Double, _ faces: [FaceSample]) -> [PostureSample] {
            detector.sample(at: t, faces: faces) {
                calls += 1
                return PostureSample.demo(faces: faces, time: t)
            }
        }
        XCTAssertTrue(scan(.nan, [face(1)]).isEmpty)
        XCTAssertEqual(scan(0, [face(1)]).first?.track, 1)
        XCTAssertEqual(scan(0.04, [face(1)]).first?.time, 0)
        XCTAssertTrue(scan(0.10, [face(1, x: 0.8)]).isEmpty)
        XCTAssertTrue(scan(0.15, [face(1)]).isEmpty)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(scan(0.2, [face(1)]).count, 1)
        XCTAssertTrue(scan(0.25, [face(2)]).isEmpty)
        detector.reset()
        XCTAssertEqual(scan(0.26, [face(2)]).first?.track, 2)
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(scan(0.5, []).isEmpty)
    }

    func testDemoFiveTilesRemainInBoundsAndCodable() throws {
        let centers = [(0.245, 0.24), (0.745, 0.24), (0.16, 0.74), (0.49, 0.74), (0.823, 0.74)]
        let faces = centers.enumerated().map { id, center in
            FaceSample(id: id, box: CGRect(x: center.0 - 0.066, y: center.1 - 0.147, width: 0.132, height: 0.294),
                       points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        }
        let sample = PostureSample.demo(faces: faces, time: 31)
        let data = try JSONEncoder().encode(AnalysisFrame(time: 31, faces: faces, poses: sample))
        let restored = try JSONDecoder().decode(AnalysisFrame.self, from: data)
        XCTAssertEqual(restored.poses.map(\.track), [0, 1, 2, 3, 4])
        for pose in restored.poses {
            XCTAssertNotNil(pose.shoulderTilt)
            XCTAssertEqual(pose.joints.count, 2)
            for point in pose.joints.values {
                XCTAssertTrue((0...1).contains(point.x) && (0...1).contains(point.y))
            }
        }
    }
}

// Geometry fixture used only in the test target.
extension PostureSample {
    static func demo(faces: [FaceSample], time: Double) -> [PostureSample] {
        faces.compactMap { face in
            let box = face.box
            let offset = 6 * sin(time * 0.9 + Double(face.id))
            let left = CGPoint(x: box.midX + 118 * box.width / 160,
                               y: box.minY + (222 + offset) * box.height / 200)
            let right = CGPoint(x: box.midX - 118 * box.width / 160,
                                y: box.minY + (222 - offset) * box.height / 200)
            return PostureSample(time: time, track: face.id, joints: [.leftShoulder: left, .rightShoulder: right],
                                 size: CGSize(width: 1280, height: 720))
        }
    }
}

extension PostureTests {
    func testTileReplacementAndQualityLossOnlyInvalidateAffectedCachedPose() {
        let detector = PostureDetector()
        let one = face(1, x: 0.25), two = face(2, x: 0.75)
        let weak = FaceSample(id: 2, box: two.box, points: [], quality: 0.12, brow: nil, eye: nil, mouth: nil)
        let body = PostureDetector.Body(nose: CGPoint(x: 0.75, y: 0.23), joints: shoulders)
        let pose = PostureDetector.associate([body], faces: [one, weak], at: 0, size: landscape)
        XCTAssertNil(pose.first?.track)
        for changed in [[one], [one, face(3, x: 0.75)], [one, weak], [one, face(2, x: 0.59)]] {
            detector.reset()
            let original = detector.sample(at: 0, faces: [one, two]) {
                PostureSample.demo(faces: [one, two], time: 0)
            }
            XCTAssertEqual(original.count, 2)
            XCTAssertEqual(detector.sample(at: 0.05, faces: changed) { [] }.map(\.track), [1])
            XCTAssertEqual(detector.sample(at: 0.15, faces: [one, two]) { [] }.map(\.track), [1])
        }
    }

    func testInvalidatingOneRecordedTileNeverExtendsTheOtherTilesExpiry() {
        let a = face(1, x: 0.25), b = face(2, x: 0.75)
        let poses = PostureSample.demo(faces: [a, b], time: 0)
        let store = RecordedFrameStore()
        defer { store.close() }
        store.append([AnalysisFrame(time: 0, faces: [a, b], poses: poses),
                      AnalysisFrame(time: 0.1, faces: [a], poses: [poses[0]])])
        let frames = [0.05, 0.1, 0.19, 0.20, 0.25].map { AnalysisFrame(time: $0, faces: [a, b]) }
        let output = RecordedPosePass.overlay(frames, from: store)
        XCTAssertEqual(output.map { $0.poses.compactMap(\.track) }, [[1, 2], [1], [1], [], []])
    }
}
