import CoreGraphics
import CoreVideo
import ImageIO
import XCTest
@testable import Telemio

private final class SceneStream {
    let cuts = SceneCuts()
    let motion = MotionEngine()
    var time = 0.0
    var change = SceneCuts.Change()
    var frame = AnalysisFrame(time: 0, faces: [])
    var events: [MotionEvent] = []

    @discardableResult
    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation = .up, faces: [Detection]) -> Bool {
        time += 0.1
        change = cuts.inspect(buffer, orientation: orientation, faces: faces, at: time)
        (frame, events) = motion.process(faces, at: time, change: change)
        cuts.remember(frame)
        return change.changed
    }
}

final class MotionTests: XCTestCase {
    private func face(_ x: Double, quality: Double = 1, brow: Double = 0.2, eye: Double = 0.1,
                      mouth: Double = 0) -> Detection {
        Detection(box: CGRect(x: x, y: 0.2, width: 0.12, height: 0.24),
                  points: [CGPoint(x: x, y: 0.3)], quality: quality, brow: brow, eye: eye, mouth: mouth)
    }

    func testMissingTileExpiresEvenWhenOtherFramesArriveAndInvalidPixelsResetTracking() throws {
        let scene = SceneStream()
        let dark = try buffer(background: 25)
        let faces = [face(0.1), face(0.7)]
        XCTAssertFalse(scene.detect(dark, faces: faces))
        let original = scene.frame.faces.map(\.id)
        XCTAssertFalse(scene.detect(dark, faces: [faces[1]]))
        scene.time += 0.25
        XCTAssertTrue(scene.detect(dark, faces: faces))
        XCTAssertEqual(scene.change.retired[original[0]], .missing)
        XCTAssertNil(scene.change.global)
        XCTAssertEqual(scene.frame.faces.last?.id, original[1])
        var gray: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_OneComponent8, nil, &gray), kCVReturnSuccess)
        XCTAssertTrue(scene.detect(try XCTUnwrap(gray), faces: faces))
        XCTAssertEqual(scene.change.global, .unavailable)
        XCTAssertTrue(scene.frame.faces.allSatisfy { $0.brow == nil })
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
        let scene = SceneStream()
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
        let detector = SceneStream()
        let image = try buffer(background: 100)
        XCTAssertFalse(detector.detect(image, orientation: .up, faces: [face(0.3)]))
        XCTAssertFalse(detector.detect(image, orientation: .up, faces: []))
        XCTAssertTrue(detector.detect(image, orientation: .up, faces: []))
        XCTAssertFalse(detector.detect(image, orientation: .up, faces: []))
    }

    func testRotatedSceneSamplesEncodedTile() throws {
        let scene = SceneStream()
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

extension MotionTests {
    func testOnlyReplacedTileLosesCalibrationAndPendingEvent() throws {
        let stream = SceneStream()
        let old = try buffer(background: 24)
        let replacement = try buffer(background: 24, region: CGRect(x: 0, y: 0, width: 0.4, height: 0.6))
        for _ in 0...12 { stream.detect(old, faces: [face(0.1), face(0.7)]) }
        let moved = [face(0.7, brow: 0.28), face(0.1, brow: 0.28)]
        stream.detect(old, faces: moved)
        XCTAssertTrue(stream.events.isEmpty)
        stream.detect(replacement, faces: moved)
        XCTAssertNil(stream.change.global)
        XCTAssertEqual(stream.change.retired, [1: .tileChanged])
        XCTAssertEqual(stream.frame.faces.map(\.id), [2, 3])
        XCTAssertEqual(stream.events.map(\.track), [2])
        XCTAssertNil(stream.frame.faces.last?.eye)
        XCTAssertNotNil(stream.frame.faces.first?.eye)
        XCTAssertFalse(stream.detect(replacement, faces: moved))
        XCTAssertTrue(stream.events.isEmpty)
    }

    func testOcclusionEndsTrackButContinuousWeakSignalOnlyResetsCalibration() throws {
        let stream = SceneStream()
        let image = try buffer(background: 30)
        let pair = [face(0.1), face(0.7)]
        for _ in 0...12 { stream.detect(image, faces: pair) }
        stream.detect(image, faces: [pair[1]])
        stream.detect(image, faces: pair)
        XCTAssertEqual(stream.frame.faces.map(\.id), [1, 2])
        stream.detect(image, faces: [pair[1]])
        stream.detect(image, faces: [pair[1]])
        XCTAssertEqual(stream.change.retired, [1: .missing])
        stream.detect(image, faces: pair)
        XCTAssertEqual(stream.frame.faces.map(\.id), [3, 2])
        XCTAssertNil(stream.frame.faces.first?.mouth)
        var reasons = [SceneCuts.Reason]()
        for _ in 0..<9 {
            stream.detect(image, faces: [pair[0], face(0.7, quality: 0.1)])
            reasons.append(contentsOf: stream.change.retired.values)
        }
        XCTAssertTrue(reasons.isEmpty)
        stream.detect(image, faces: pair)
        XCTAssertEqual(stream.frame.faces.map(\.id), [3, 2])
        XCTAssertNil(stream.frame.faces.last?.eye)
        XCTAssertTrue(stream.events.isEmpty)
    }

    func testTwoAmbiguousCrossingsLeaveSeparateStableTileIntact() throws {
        let stream = SceneStream()
        let image = try buffer(background: 25)
        let grid = [0.10, 0.17, 0.46, 0.53, 0.82].map { face($0) }
        for _ in 0...12 { stream.detect(image, faces: grid) }
        stream.detect(image, faces: [face(0.135), face(0.135), face(0.495), face(0.495), grid[4]])
        XCTAssertEqual(stream.change.retired, [1: .ambiguous, 2: .ambiguous, 3: .ambiguous, 4: .ambiguous])
        XCTAssertEqual(stream.frame.faces.map(\.id), [6, 7, 8, 9, 5])
        XCTAssertTrue(stream.frame.faces.prefix(4).allSatisfy { $0.eye == nil })
        XCTAssertNotNil(stream.frame.faces.last?.eye)
    }

    func testGlobalCutGapAndLatePacketCannotReviveRetiredTrack() throws {
        let stream = SceneStream()
        let dark = try buffer(background: 25), bright = try buffer(background: 215)
        let pair = [face(0.1), face(0.7)]
        stream.detect(dark, faces: pair)
        stream.detect(bright, faces: pair)
        XCTAssertEqual(stream.change.global, .sceneChanged)
        XCTAssertEqual(stream.frame.faces.map(\.id), [3, 4])
        _ = stream.motion.process(pair, at: stream.time, change: .init(retired: [3: .tileChanged]))
        stream.detect(bright, faces: pair)
        XCTAssertEqual(stream.frame.faces.map(\.id), [3, 4])
        stream.time += 0.45
        stream.detect(bright, faces: pair)
        XCTAssertEqual(stream.change.global, .frameGap)
        XCTAssertEqual(stream.frame.faces.map(\.id), [5, 6])
    }

    func testBoxOnlyAndSpotlightChangeDoNotDependOnLandmarks() throws {
        let stream = SceneStream()
        let image = try buffer(background: 25)
        func box(_ x: Double, _ width: Double) -> Detection {
            Detection(box: CGRect(x: x, y: 0.2, width: width, height: 0.24),
                      points: [], quality: 0, brow: .nan, eye: .nan, mouth: .nan)
        }
        let pair = [box(0.1, 0.12), box(0.7, 0.12)]
        for _ in 0...15 { XCTAssertFalse(stream.detect(image, faces: pair)) }
        stream.detect(image, faces: [box(0.055, 0.21), pair[1]])
        XCTAssertEqual(stream.change.retired, [1: .layoutChanged])
        XCTAssertEqual(stream.frame.faces.map(\.id), [3, 2])
        XCTAssertTrue(stream.frame.faces.allSatisfy { !$0.hasLandmarks && $0.brow == nil })
        XCTAssertTrue(stream.events.isEmpty)
    }
}

extension MotionTests {
    func testMergedFaceDoesNotResolveAnEquidistantPairByDetectionOrder() throws {
        let image = try buffer(background: 96)
        let stream = SceneStream()
        let pair = [face(0.1), face(0.17), face(0.8)]
        for _ in 0...12 { stream.detect(image, faces: pair) }
        stream.detect(image, faces: [face(0.135), pair[2]])
        XCTAssertEqual(stream.change.retired, [1: .ambiguous, 2: .ambiguous])
        XCTAssertEqual(stream.frame.faces.map(\.id), [4, 3])
        XCTAssertNil(stream.frame.faces.first?.brow)
        XCTAssertNotNil(stream.frame.faces.last?.brow)
    }

    func testContinuityCountersSeparatePerTrackReasonsFromGlobalCutTimes() {
        var batch = Analyzer.Batch()
        func report(_ time: Double, _ change: SceneCuts.Change) {
            var packet = Analyzer.Packet(frame: AnalysisFrame(time: time, faces: []),
                                         events: [], suggestion: nil, costMS: 1)
            packet.record(change)
            batch.collectResets(packet)
        }
        report(0, .init())
        report(1, .init(retired: [2: .tileChanged, 4: .tileChanged]))
        report(2, .init(global: .frameGap))
        report(3, .init(retired: [8: .lowSignal, 9: .tileChanged]))
        report(4, .init(global: .sceneChanged))
        XCTAssertEqual(batch.globalResets, [.frameGap: 1, .sceneChanged: 1])
        XCTAssertEqual(batch.trackResets, [.tileChanged: 3, .lowSignal: 1])
        XCTAssertEqual(batch.cuts, [2, 4])
    }
}
