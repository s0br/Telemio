import XCTest
@testable import Telemio

final class KinematicTests: XCTestCase {
    private var geometry: FaceGeometry {
        FaceGeometry(yaw: 0, pitch: 0, roll: 3, leftEye: 0.11, rightEye: 0.1,
                     leftBrow: 0.22, rightBrow: 0.2, lipWidth: 0.68, lipHeight: 0.15, pupilOffset: 0)
    }

    private func face(_ geometry: FaceGeometry?, x: Double = 0.1, mouth: Double = 0.01,
                      quality: Double = 0.95) -> Detection {
        Detection(box: CGRect(x: x, y: 0.2, width: 0.12, height: 0.25), points: [], quality: quality,
                  brow: 0.21, eye: ((geometry?.leftEye ?? .nan) + (geometry?.rightEye ?? .nan)) / 2,
                  mouth: mouth, geometry: geometry)
    }

    func testGeometryRotatesWithEyesAndRejectsDivergentPupilEstimates() throws {
        let affine = CGAffineTransform(translationX: 300, y: 120).rotated(by: .pi / 3)
        func polygon(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> [CGPoint] {
            [CGPoint(x: x, y: y), CGPoint(x: x+w, y: y), CGPoint(x: x+w, y: y+h),
             CGPoint(x: x, y: y+h)].map { $0.applying(affine) }
        }
        func project(_ rightPupil: Double) -> FaceMeasurements {
            FaceMeasurements(leftEye: polygon(0, 0, 40, 11), rightEye: polygon(100, 0, 40, 11),
               leftBrow: polygon(0, 20, 40, 11), rightBrow: polygon(100, 22, 40, 11),
               innerLips: polygon(40, -50, 60, 3), outerLips: polygon(35, -54, 70, 12),
               leftPupil: CGPoint(x: 24, y: 5.5).applying(affine),
               rightPupil: CGPoint(x: rightPupil, y: 5.5).applying(affine))
        }
        let m = project(124)
        XCTAssertEqual(try XCTUnwrap(m.geometry.lipWidth), 0.7, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(m.geometry.lipHeight), 0.12, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(m.geometry.leftEye), 0.11, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(m.geometry.rightBrow), 0.22, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(m.geometry.pupilOffset), 0.1, accuracy: 1e-6)
        XCTAssertNil(project(107).geometry.pupilOffset)
    }

    func testBlinkPeakReturnAndRateAreCausalAndTrackLocal() throws {
        let engine = MotionEngine()
        var events: [MotionEvent] = []
        var result: [FaceSample] = []
        for tick in 0...280 {
            var g = geometry
            if (40..<43).contains(tick) {
                g.leftEye = tick == 41 ? 0.011 : 0.03
                g.rightEye = tick == 41 ? 0.01 : 0.03
            }
            let a = face(g), b = face(geometry, x: 0.67)
            let packet = engine.process(tick.isMultiple(of: 2) ? [a, b] : [b, a], at: Double(tick) / 20)
            events += packet.events.filter { $0.label == "Blink" }
            result = packet.frame.faces
            if tick < 43 { XCTAssertTrue(events.isEmpty) }
            if tick < 220 { XCTAssertNil(result.first?.dynamics?.blinkRate) }
        }
        XCTAssertEqual(events.count, 1)
        let blink = try XCTUnwrap(events.first)
        XCTAssertEqual(blink.track, 1)
        XCTAssertEqual(blink.start, 2)
        XCTAssertEqual(blink.peakTime, 2.05)
        XCTAssertEqual(blink.end, 2.15)
        XCTAssertEqual(blink.change, -90, accuracy: 0.01)
        let dynamics = try XCTUnwrap(result.first?.dynamics)
        XCTAssertEqual(try XCTUnwrap(dynamics.blinkMS), 150, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(dynamics.blinkRate), 60 / 12.85, accuracy: 0.05)
        XCTAssertEqual(result.last?.dynamics?.blinkRate, 0)
        XCTAssertNil(result.last?.dynamics?.blinkMS)
        XCTAssertEqual(try XCTUnwrap(dynamics.lipWidth), 68, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(dynamics.lipGap), 1, accuracy: 0.001)
        XCTAssertFalse(dynamics.summary.isEmpty)
        XCTAssertNoThrow(try JSONEncoder().encode(result))
    }

    func testMissingGeometryDropoutLongClosureAndOneEyeNeverCountAsBlink() {
        let engine = MotionEngine()
        for tick in 0...240 {
            var g = geometry
            if (50...57).contains(tick) || (100...125).contains(tick) || (180...185).contains(tick) {
                g.leftEye = 0.01
                g.rightEye = 0.01
            }
            if (150...156).contains(tick) { g.leftEye = 0.01 }
            let result = engine.process(tick == 56 ? [] : [face(tick == 184 ? nil : g)], at: Double(tick) / 20)
            XCTAssertFalse(result.events.contains { $0.label == "Blink" })
            if tick == 184 { XCTAssertNil(result.frame.faces.first?.dynamics) }
        }
        engine.resetTracks()
        XCTAssertNil(engine.process([face(geometry, quality: 0.2)], at: 12.5).frame.faces.first?.dynamics)
    }

    func testCompletedMovementsRequireRecoveryAndTrackTheirPeak() throws {
        let engine = MotionEngine()
        var markers: [MotionEvent] = []
        for tick in 0...210 {
            var g = geometry
            if (55..<61).contains(tick) { g.pupilOffset = 0.18 }
            if (65..<71).contains(tick) { g.pitch = -14; g.pupilOffset = 0.2 }
            if (80..<85).contains(tick) { g.yaw = 17 }
            if (90..<95).contains(tick) { g.yaw = -20 }
            if (100..<105).contains(tick) { g.lipWidth = 0.85; g.lipHeight = 0.08 }
            if (115..<123).contains(tick) { g.leftBrow = 0.35; g.leftEye = 0.035 }
            let mouth = (140..<175).contains(tick) ? 0.21 : 0.01
            let packet = engine.process([face(g, mouth: mouth)], at: Double(tick) / 20)
            if tick == 66 { XCTAssertNil(packet.frame.faces.first?.dynamics?.pupilShift) }
            markers += packet.events.filter { $0.peakTime != nil }
        }
        for prefix in ["Pupil shift", "Head nod", "Head shake", "Lip widening", "Lip thinning",
                       "Eye asymmetry", "Brow asymmetry", "Mouth opening cycle"] {
            let matching = markers.filter { $0.label.hasPrefix(prefix) }
            XCTAssertEqual(matching.count, 1, prefix)
            let m = try XCTUnwrap(matching.first)
            let peak = try XCTUnwrap(m.peakTime)
            XCTAssertGreaterThanOrEqual(peak, m.start)
            XCTAssertLessThan(peak, m.end)
        }
    }

    func testSparseInputAndBadLandmarksNeverFillMissingReadings() throws {
        let engine = MotionEngine()
        for tick in 0...80 {
            var g = geometry
            g.pupilOffset = .nan
            g.roll = .infinity
            g.lipWidth = -.infinity
            let sample = engine.process([face(g)], at: Double(tick) / 5)
            let d = try XCTUnwrap(sample.frame.faces.first?.dynamics)
            XCTAssertNil(d.roll)
            XCTAssertNil(d.blinkRate)
            XCTAssertNil(d.lipWidth)
            XCTAssertNil(d.pupilShift)
            XCTAssertEqual(d.lipGap, 1)
            XCTAssertTrue(sample.events.isEmpty)
            XCTAssertNoThrow(try JSONEncoder().encode(d))
        }
    }

    func testQuickTurnCanCrossCenterBetweenFrames() throws {
        let engine = MotionEngine()
        var markers: [MotionEvent] = []
        for i in 0...25 {
            var g = geometry
            if (15...17).contains(i) { g.yaw = 18 }
            if (18...20).contains(i) { g.yaw = -22 }
            markers += engine.process([face(g)], at: Double(i) / 10).events
        }
        XCTAssertEqual(markers.count, 1)
        let turn = try XCTUnwrap(markers.first)
        XCTAssertTrue(turn.label.hasPrefix("Head shake"))
        XCTAssertEqual(turn.start, 1.5)
        XCTAssertEqual(turn.peakTime, 1.8)
        XCTAssertEqual(turn.end, 2.1)
    }

    private func frame(_ t: Double, width: Double = 0.18, span: Double = 0.4,
                       wrist: CGPoint? = nil, tilt: Double = 0, poseTime: Double? = nil) -> AnalysisFrame {
        let f = FaceSample(id: 2, box: CGRect(x: 0.5 - width / 2, y: 0.13, width: width, height: 0.24),
                           points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        var joints: [PostureSample.Joint: CGPoint] = [
            .leftShoulder: CGPoint(x: 0.5 - span / 2, y: 0.62),
            .rightShoulder: CGPoint(x: 0.5 + span / 2, y: 0.62 + tilt)
        ]
        if let wrist {
            joints[.leftWrist] = wrist
            joints[.leftElbow] = CGPoint(x: 0.22, y: 0.55)
        }
        let pose = PostureSample(time: poseTime ?? t, track: 2, joints: joints, size: CGSize(width: 800, height: 800))
        return AnalysisFrame(time: t, faces: [f], poses: [pose].compactMap { $0 })
    }

    func testViewScaleDoesNotCauseLeanAndCachedPosesCannotConfirm() throws {
        let body = BodyDynamics()
        for i in 0..<10 {
            let zoom = i < 6 ? 1 : 1.25
            XCTAssertTrue(body.process(frame(Double(i) / 5, width: 0.18 * zoom, span: 0.4 * zoom)).isEmpty)
        }
        XCTAssertTrue(body.process(frame(2, width: 0.25)).isEmpty)
        XCTAssertTrue(body.process(frame(2.2, width: 0.25, poseTime: 2)).isEmpty)
        XCTAssertTrue(body.process(frame(2.3, width: 0.25)).isEmpty)
        let events = body.process(frame(2.5, width: 0.25))
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(try XCTUnwrap(events.first).label.hasPrefix("Lean cue"))
        XCTAssertTrue(body.process(frame(2.7, width: 0.25)).isEmpty)
        body.reset()
        XCTAssertTrue(body.process(frame(2.9, width: 0.18)).isEmpty)
    }

    func testWristApproachRepeatedMotionAndShoulderMarkers() {
        let body = BodyDynamics()
        var markers: [MotionEvent] = []
        for i in 0...17 {
            var wrist = CGPoint(x: 0.35, y: 0.62)
            if (2...5).contains(i) { wrist = CGPoint(x: 0.51, y: 0.26) }
            if i > 7 { wrist.x = i.isMultiple(of: 2) ? 0.2 : 0.32 }
            markers += body.process(frame(Double(i) / 5, wrist: wrist, tilt: i >= 10 ? 0.12 : 0))
        }
        XCTAssertEqual(markers.filter { $0.label.contains("near face") }.count, 1)
        XCTAssertEqual(markers.filter { $0.label.contains("repeated movement") }.count, 1)
        XCTAssertEqual(markers.filter { $0.label.contains("Shoulder slope") }.count, 1)
        XCTAssertTrue(markers.allSatisfy { $0.track == 2 && $0.change.isFinite })
    }
}

extension KinematicTests {
    func testInterruptedOrRepeatedShortOpeningsDoNotBecomeSustainedEvents() {
        // Geometry controls for short syllabic openings, bursts, partial views,
        // and an unavailable aperture during an otherwise sustained opening.
        for variant in 0...3 {
            let engine = MotionEngine()
            var markers: [MotionEvent] = []
            for tick in 0...135 {
                var open = (60..<96).contains(tick)
                if variant == 0 { open = open && tick % 6 < 3 }
                if variant == 1 { open = open && tick % 16 < 11 }
                let quality = variant == 2 && tick == 78 ? 0.53 : 0.95
                let aperture = variant == 3 && tick == 78 ? Double.nan : (open ? 0.21 : 0.01)
                let signal = face(geometry, mouth: aperture, quality: quality)
                markers += engine.process([signal], at: Double(tick) / 20).events
            }
            XCTAssertFalse(markers.contains { $0.label == "Sustained opening" || $0.label == "Mouth opening cycle" },
                           "variant \(variant)")
        }
    }

    func testQualityLossBreaksPendingFacialCyclesBeforeRecovery() {
        let engine = MotionEngine()
        var markers: [MotionEvent] = []
        for tick in 0...150 {
            var g = geometry
            if (50..<55).contains(tick) { g.leftEye = 0.012; g.rightEye = 0.01 }
            if (72..<77).contains(tick) { g.pitch = -17 }
            if (94..<99).contains(tick) { g.yaw = 17 }
            if (105..<110).contains(tick) { g.yaw = -19 }
            let quality = [54, 76, 102].contains(tick) ? 0.1 : 0.95
            markers += engine.process([face(g, quality: quality)], at: Double(tick) / 20).events
        }
        XCTAssertFalse(markers.contains { $0.label == "Blink" || $0.label.hasPrefix("Head nod") || $0.label.hasPrefix("Head shake") })
    }

    func testPoseLossInterruptsWristApproachAndPostureChangeBetweenReadings() {
        for variant in 0...2 {
            let body = BodyDynamics()
            let far = CGPoint(x: 0.35, y: 0.62), near = CGPoint(x: 0.51, y: 0.26)
            for i in 0..<7 { XCTAssertTrue(body.process(frame(Double(i) / 5, wrist: far)).isEmpty) }
            let start = frame(1.4, width: 0.26, wrist: near, tilt: 0.12)
            XCTAssertTrue(body.process(start).isEmpty)
            let face = FaceSample(id: 2, box: start.faces[0].box, points: [], quality: variant == 0 ? 0.15 : 1,
                                  brow: nil, eye: nil, mouth: nil)
            let poses = variant == 1 ? [] : (variant == 2 ? start.poses + start.poses : start.poses)
            XCTAssertTrue(body.process(AnalysisFrame(time: 1.5, faces: [face], poses: poses)).isEmpty)
            for i in 8...13 {
                XCTAssertTrue(body.process(frame(Double(i) / 5, width: 0.26, wrist: near, tilt: 0.12)).isEmpty)
            }
        }
    }
}
