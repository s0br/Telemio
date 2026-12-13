import CoreGraphics
import CoreVideo
import ImageIO
import XCTest
@testable import Telemio

final class MotionTests: XCTestCase {
    private func face(_ x: Double, quality: Double = 1, brow: Double = 0.2, eye: Double = 0.1,
                      mouth: Double = 0) -> Detection {
        Detection(box: CGRect(x: x, y: 0.2, width: 0.12, height: 0.24),
                  points: [CGPoint(x: x, y: 0.3)], quality: quality, brow: brow, eye: eye, mouth: mouth)
    }

    func testIndependentMeasurementsAndEvents() throws {
        let engine = MotionEngine()
        let a = face(0.1)
        let b = face(0.7, brow: 0.3)
        for f in 0...12 {
            let result = engine.process([a, b], at: Double(f) * 0.1)
            XCTAssertEqual(result.frame.faces.map(\.id), [1, 2])
            if f < 12 { XCTAssertNil(result.frame.faces.first?.brow) }
            XCTAssertTrue(result.events.isEmpty)
        }
        let moved = face(0.1, brow: 0.24, eye: 0.05, mouth: 0.04)
        XCTAssertTrue(engine.process([b, moved], at: 1.3).events.isEmpty)
        let result = engine.process([b, moved], at: 1.4)
        XCTAssertEqual(result.frame.faces.map(\.id), [2, 1])
        XCTAssertEqual(try XCTUnwrap(result.frame.faces.first?.brow), 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(result.frame.faces.last?.eye), -50, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(result.frame.faces.last?.mouth), 40, accuracy: 0.001)
        XCTAssertEqual(result.events.map(\.label), ["Brow raised", "Eyes narrowed", "Mouth opened"])
        XCTAssertEqual(result.events.map { $0.change.rounded() }, [20, -50, 40])
        XCTAssertTrue(result.events.allSatisfy { $0.track == 1 && $0.start == 1.3 && $0.end == 1.4 })
        XCTAssertTrue(engine.process([b, moved], at: 1.5).events.isEmpty)
    }

    func testMissingMeasurementsAndNonIncreasingTimes() throws {
        let engine = MotionEngine()
        for f in 0...12 { _ = engine.process([face(0.1)], at: Double(f) * 0.1) }
        let result = engine.process([face(0.1, eye: .nan), face(.infinity)], at: 1.3)
        XCTAssertEqual(result.frame.faces.count, 1)
        let sample = try XCTUnwrap(result.frame.faces.first)
        XCTAssertNil(sample.eye)
        XCTAssertNotNil(sample.brow)
        XCTAssertNoThrow(try JSONEncoder().encode(result.frame))
        for t in [1.3, 0.1, .nan, .infinity] {
            let repeated = engine.process([], at: t)
            XCTAssertEqual(repeated.frame.time, 1.3)
            XCTAssertTrue(repeated.events.isEmpty)
        }
        XCTAssertNil(engine.process([face(0.1, quality: 0.4)], at: 1.4).frame.faces.first?.brow)
        XCTAssertTrue(engine.process([], at: 1.5).frame.faces.isEmpty)
        let fresh = try XCTUnwrap(engine.process([face(0.1)], at: 2.4).frame.faces.first)
        XCTAssertEqual(fresh.id, 2)
        XCTAssertNil(fresh.eye)
    }

    func testSceneCutRecalibratesWithFreshID() throws {
        let engine = MotionEngine()
        let a = face(0.1)
        for f in 0...12 { _ = engine.process([a], at: Double(f) * 0.1) }
        XCTAssertNotNil(engine.process([a], at: 1.3).frame.faces.first?.eye)
        engine.resetTracks()
        XCTAssertTrue(engine.process([a], at: 1.1).frame.faces.isEmpty)
        let next = engine.process([face(0.1, eye: 0.02)], at: 1.4)
        let replacement = try XCTUnwrap(next.frame.faces.first)
        XCTAssertEqual(replacement.id, 2)
        XCTAssertNil(replacement.eye)
        XCTAssertTrue(next.events.isEmpty)
    }

    func testSceneCutIgnoresSmallChangesAndRespondsOnceToBroadChange() throws {
        let scene = SceneCuts()
        let a = face(0.1)
        let b = face(0.7)
        let dark = try buffer(background: 25)
        let smallChange = try buffer(background: 41, region: a.box)
        let tileChange = try buffer(background: 41, region: CGRect(x: 0, y: 0, width: 0.4, height: 0.6))
        XCTAssertFalse(scene.detect(dark, orientation: .up, faces: [a, b]))
        XCTAssertFalse(scene.detect(smallChange, orientation: .up, faces: [b, a]))
        XCTAssertFalse(scene.detect(tileChange, orientation: .up, faces: []))
        XCTAssertTrue(scene.detect(tileChange, orientation: .up, faces: [a, b]))
        XCTAssertFalse(scene.detect(tileChange, orientation: .up, faces: [b, a]))
    }

    func testTwoEmptyFramesResetOnce() throws {
        let detector = SceneCuts()
        let image = try buffer(background: 100)
        XCTAssertFalse(detector.detect(image, orientation: .up, faces: [face(0.3)]))
        XCTAssertFalse(detector.detect(image, orientation: .up, faces: []))
        XCTAssertTrue(detector.detect(image, orientation: .up, faces: []))
        XCTAssertFalse(detector.detect(image, orientation: .up, faces: []))
    }

    func testRotatedSceneSamplesEncodedTile() throws {
        let scene = SceneCuts()
        let dark = try buffer(background: 25)
        let right = try buffer(background: 25, region: CGRect(x: 0, y: 0.65, width: 0.6, height: 0.35))
        XCTAssertFalse(scene.detect(dark, orientation: .right, faces: [face(0.1)]))
        XCTAssertTrue(scene.detect(right, orientation: .right, faces: [face(0.1)]))
    }

    private func buffer(background: UInt8, region: CGRect = .null) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let width = 96, height = 64
        let result = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
        XCTAssertEqual(result, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(created)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixelBuffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in 0..<height {
            for x in 0..<width {
                let point = CGPoint(x: Double(x) / Double(width), y: Double(y) / Double(height))
                let color: UInt8 = region.contains(point) ? 220 : background
                memset(base.advanced(by: y * stride + x * 4), Int32(color), 4)
            }
        }
        return pixelBuffer
    }
}

extension MotionTests {
    func testSustainedOpeningFollowsTrackThroughReordering() throws {
        let engine = MotionEngine()
        var events: [MotionEvent] = []
        for tick in 0...40 {
            let first = face(0.1, mouth: tick >= 14 ? 0.22 : 0.02)
            let second = face(0.7, mouth: 0.02)
            let input = tick.isMultiple(of: 2) ? [first, second] : [second, first]
            let result = engine.process(input, at: Double(tick) / 10)
            events += result.events.filter { $0.label == "Sustained opening" }
            if tick < 26 { XCTAssertTrue(events.isEmpty) }
        }
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.track, 1)
        XCTAssertEqual(event.start, 1.4, accuracy: 1e-8)
        XCTAssertEqual(event.end, 2.6, accuracy: 1e-8)
        XCTAssertEqual(event.change, 200, accuracy: 1e-6)
    }
}
