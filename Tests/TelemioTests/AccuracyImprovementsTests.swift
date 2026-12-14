import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import XCTest
@testable import Telemio

/// Deterministic unit & synthetic engineering regression tests for accuracy improvements.
/// Strictly separate from real-world accuracy (which requires independent human labels).
final class AccuracyImprovementsTests: XCTestCase {
    private typealias V = ResearchValidation

    private func event(_ t: Double, _ label: String = "Blink", track: Int = 1,
                       category: MotionEvent.Category? = nil, epoch: UInt64 = 0) -> MotionEvent {
        MotionEvent(track: track, start: t, end: t + 0.16, label: label, change: -60,
                    category: category, sourceEpoch: epoch)
    }

    private func pixelBuffer(background: UInt8, region: CGRect = .null) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let width = 96, height = 64
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created), kCVReturnSuccess)
        let buffer = try XCTUnwrap(created)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let pt = CGPoint(x: Double(x) / Double(width), y: Double(y) / Double(height))
                let color: UInt8 = region.contains(pt) ? 225 : background
                memset(base.advanced(by: y * stride + x * 4), Int32(color), 4)
            }
        }
        return buffer
    }

    func testScoreComputesF1AndErrorRateOnlyWhenBothPrecisionAndRecallDefined() throws {
        let ref = V.Reference(events: [
            .init(category: .blink, start: 1),
            .init(category: .blink, start: 2),
            .init(category: .blink, start: 3)
        ], toleranceSeconds: 0.2)
        var coverage = V.Coverage(frames: 400, availableFrames: 360, abstainedTrackFrames: 12, calibratedSeconds: 60)
        coverage.usableCoverage = 0.9
        let scored = V.score(.blink, reference: ref,
                             predictions: [event(0.9), event(2.1), event(5.0), event(6.0)],
                             availableFrames: 360, boxesOnly: false, coverage: coverage)
        XCTAssertEqual(scored.precision, 0.5)
        XCTAssertEqual(try XCTUnwrap(scored.recall), 2.0 / 3.0, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(scored.f1), 4.0 / 7.0, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(scored.errorRate1MinusF1), 3.0 / 7.0, accuracy: 1e-8)
        XCTAssertEqual(scored.abstentions, 12)

        // Zero matches when both precision and recall are defined -> F1 = 0, 1 - F1 = 1.
        let zeroMatch = V.score(.blink, reference: ref, predictions: [event(9.0)],
                                availableFrames: 100, boxesOnly: false)
        XCTAssertEqual(zeroMatch.precision, 0)
        XCTAssertEqual(zeroMatch.recall, 0)
        XCTAssertEqual(zeroMatch.f1, 0)
        XCTAssertEqual(zeroMatch.errorRate1MinusF1, 1)

        // Undefined precision (zero predictions) -> F1 & 1-F1 omitted.
        let noPreds = V.score(.blink, reference: ref, predictions: [], availableFrames: 100, boxesOnly: false)
        XCTAssertNil(noPreds.precision)
        XCTAssertEqual(noPreds.recall, 0)
        XCTAssertNil(noPreds.f1)
        XCTAssertNil(noPreds.errorRate1MinusF1)

        // Negative control (zero references) -> F1 & 1-F1 omitted.
        let negCtrl = V.score(.blink, reference: .init(events: [], categories: [.blink]),
                              predictions: [event(1.0)], availableFrames: 100, boxesOnly: false)
        XCTAssertNil(negCtrl.recall)
        XCTAssertNil(negCtrl.f1)
        XCTAssertNil(negCtrl.errorRate1MinusF1)

        // Unsupported -> never fabricates scores.
        let unsupported = V.score(.blink, reference: ref, predictions: [], availableFrames: 0, boxesOnly: false)
        XCTAssertEqual(unsupported.status, "unsupported")
        XCTAssertNil(unsupported.f1)
        XCTAssertNil(unsupported.errorRate1MinusF1)
    }

    func testTrackContinuityComputesIdentitySwitchesFragmentationAndCoverage() throws {
        let leftTile = V.Tile(x: 0.0, y: 0.0, width: 0.45, height: 1.0)
        let rightTile = V.Tile(x: 0.55, y: 0.0, width: 0.45, height: 1.0)
        let annotations = [
            V.TrackAnnotation(participant: "P1", start: 0.0, end: 0.4, tile: leftTile, cutEpoch: 0),
            V.TrackAnnotation(participant: "P1", start: 0.4, end: 0.6, tile: rightTile, cutEpoch: 1),
            V.TrackAnnotation(participant: "P2", start: 0.0, end: 0.6, tile: rightTile, cutEpoch: 0)
        ]
        var counter = V.TrackContinuityCounter(annotations)
        func sample(_ id: Int, x: Double, quality: Double = 0.9, landmarks: Bool = true) -> FaceSample {
            FaceSample(id: id, box: CGRect(x: x, y: 0.2, width: 0.15, height: 0.25),
                       points: landmarks ? [CGPoint(x: x + 0.05, y: 0.3)] : [],
                       quality: quality, brow: nil, eye: nil, mouth: nil)
        }
        // t=0.0: P1 -> track 1 (usable), P2 -> track 2 (usable)
        counter.append(AnalysisFrame(time: 0.0, faces: [sample(1, x: 0.1), sample(2, x: 0.7)], sourceEpoch: 1))
        // t=0.1: P1 switches to track 3 (1 switch!), P2 missing (missedFrames=1)
        counter.append(AnalysisFrame(time: 0.1, faces: [sample(3, x: 0.1)], sourceEpoch: 1))
        // t=0.2: P1 track 3 (low quality -> visible but not usable), P2 track 2 (recovered -> 0 switch!)
        counter.append(AnalysisFrame(time: 0.2, faces: [sample(3, x: 0.1, quality: 0.2), sample(2, x: 0.7)], sourceEpoch: 1))
        // t=0.3: P1 ambiguous (two faces inside leftTile), P2 track 2
        counter.append(AnalysisFrame(time: 0.3, faces: [sample(3, x: 0.1), sample(9, x: 0.12), sample(2, x: 0.7)], sourceEpoch: 1))
        // t=0.4: Cut epoch 1 for P1 moves to rightTile; P2 also claims rightTile -> ambiguous for both!
        // Use only t=0.5 where P1 is in rightTile with track 4 (new cutEpoch -> NOT an ID switch)
        counter.append(AnalysisFrame(time: 0.5, faces: [sample(4, x: 0.7)], sourceEpoch: 2))

        let report = counter.report
        let p1 = try XCTUnwrap(report.participants.first { $0.participant == "P1" }?.summary)
        let p2 = try XCTUnwrap(report.participants.first { $0.participant == "P2" }?.summary)
        // P1: 5 annotated frames (t=0.0, 0.1, 0.2, 0.3, 0.5). At t=0.5 P1 & P2 both claim track 4 -> ambiguous!
        // Let's verify exact counts: t=0.0..0.2 visible (3), t=0.3 ambiguous, t=0.5 ambiguous (shared with P2).
        XCTAssertEqual(p1.annotatedFrames, 5)
        XCTAssertEqual(p1.visibleFrames, 3)
        XCTAssertEqual(p1.usableFrames, 2)
        XCTAssertEqual(p1.ambiguousFrames, 2)
        XCTAssertEqual(p1.comparableTransitions, 2) // 1->3 and 3->3
        XCTAssertEqual(p1.identitySwitches, 1)
        XCTAssertEqual(try XCTUnwrap(p1.identitySwitchRate), 0.5, accuracy: 1e-8)
        XCTAssertEqual(p1.fragmentation, 1) // 2 distinct tracks in 1 observed span
        XCTAssertEqual(p2.missedFrames, 1)
        XCTAssertEqual(p2.identitySwitches, 0)
        XCTAssertEqual(p2.fragmentation, 0)

        // Ensure zero raw geometry leaks into serialized JSON.
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        for forbidden in ["tile", "width", "height"] {
            XCTAssertFalse(json.contains(forbidden), "Serialized continuity leaked \(forbidden)")
        }

        // Empty-observation continuity omits switch rate and fragmentation (never 0).
        var empty = V.TrackContinuityCounter([V.TrackAnnotation(participant: "P1", start: 0, end: 1, tile: leftTile)])
        empty.append(AnalysisFrame(time: 0.1, faces: [], sourceEpoch: 1))
        XCTAssertEqual(empty.report.overall.visibilityCoverage, 0)
        XCTAssertNil(empty.report.overall.identitySwitchRate)
        XCTAssertNil(empty.report.overall.fragmentation)
    }

    func testExtendedConditionsAndProvenanceValidationRejectNonIndependentSources() throws {
        let validJSON = """
        {
          "labelProvenance": "independent_human_dual_blind",
          "categories": ["blink"],
          "events": [{"category": "blink", "start": 1.0, "participant": "P1"}],
          "conditions": [
            {"kind": "control", "start": 0.0, "end": 1.0},
            {"kind": "occlusion", "start": 1.0, "end": 2.0},
            {"kind": "glare", "start": 2.0, "end": 3.0},
            {"kind": "crossing", "start": 3.0, "end": 4.0},
            {"kind": "noFace", "start": 4.0, "end": 5.0},
            {"kind": "speechOverlap", "start": 5.0, "end": 6.0}
          ],
          "trackAnnotations": [
            {"participant": "P1", "start": 0.0, "end": 6.0, "tile": {"x": 0.0, "y": 0.0, "width": 0.5, "height": 1.0}}
          ]
        }
        """
        let decoded = try JSONDecoder().decode(V.Reference.self, from: Data(validJSON.utf8))
        XCTAssertNoThrow(try decoded.validate(duration: 6.0))

        for bad in ["telemio", "telemio_output", "agent_consensus", "ai_model", "consensus", ""] {
            var tampered = decoded
            tampered.labelProvenance = bad
            XCTAssertThrowsError(try tampered.validate(duration: 6.0), "Accepted forbidden provenance \(bad)")
        }

        // Reject overlapping track spans for the same participant.
        let tile = V.Tile(x: 0, y: 0, width: 0.5, height: 1)
        let overlapping = V.Reference(events: [], trackAnnotations: [
            .init(participant: "P1", start: 0, end: 2, tile: tile),
            .init(participant: "P1", start: 1.5, end: 3, tile: tile)
        ])
        XCTAssertThrowsError(try overlapping.validate(duration: 4))
    }

    func testSceneCutsBridgesBriefHighFPSHiccupAndRetiresAfter200ms() throws {
        let cuts = SceneCuts()
        let motion = MotionEngine()
        let bg = try pixelBuffer(background: 30)
        let replaced = try pixelBuffer(background: 30, region: CGRect(x: 0, y: 0, width: 0.4, height: 0.6))
        let f1 = Detection(box: CGRect(x: 0.1, y: 0.2, width: 0.12, height: 0.24),
                           points: [], quality: 0.95, brow: 0.2, eye: 0.1, mouth: 0.01)
        let f2 = Detection(box: CGRect(x: 0.7, y: 0.2, width: 0.12, height: 0.24),
                           points: [], quality: 0.95, brow: 0.2, eye: 0.1, mouth: 0.01)
        func step(_ buf: CVPixelBuffer, _ faces: [Detection], at t: Double) -> (SceneCuts.Change, AnalysisFrame) {
            let change = cuts.inspect(buf, orientation: .up, faces: faces, at: t)
            let (frame, _) = motion.process(faces, at: t, change: change)
            cuts.remember(frame)
            return (change, frame)
        }
        // Establish tracks at 25 fps (dt = 0.04s).
        for i in 0...5 { _ = step(bg, [f1, f2], at: Double(i) * 0.04) }
        // 3 consecutive missed frames (120 ms < 200 ms) must bridge without resetting track 1!
        for i in 6...8 {
            let (c, _) = step(bg, [f2], at: Double(i) * 0.04)
            XCTAssertTrue(c.retired.isEmpty, "Prematurely retired at 25fps frame \(i)")
        }
        let (reacquiredChange, reacquiredFrame) = step(bg, [f1, f2], at: 9 * 0.04)
        XCTAssertTrue(reacquiredChange.retired.isEmpty)
        XCTAssertEqual(reacquiredFrame.faces.map(\.id), [1, 2])

        // 5 consecutive missed frames (200 ms) must retire track 1 as .missing.
        var retiredMissing = false
        for i in 10...14 {
            let (c, _) = step(bg, [f2], at: Double(i) * 0.04)
            if c.retired[1] == .missing { retiredMissing = true }
        }
        XCTAssertTrue(retiredMissing)

        // Tile background replacement still retires immediately on frame 1.
        _ = step(bg, [f1, f2], at: 15 * 0.04)
        let (cutChange, _) = step(replaced, [f1, f2], at: 16 * 0.04)
        XCTAssertEqual(cutChange.retired[3], .tileChanged)
    }

    func testFaceDynamicsPreservesBaselinesDeduplicatesNodsShakesAndBacktracksOnset() throws {
        let engine = MotionEngine()
        let neutral = FaceGeometry(yaw: 0, pitch: 0, roll: 0, leftEye: 0.10, rightEye: 0.10,
                                   leftBrow: 0.22, rightBrow: 0.22, lipWidth: 0.68, lipHeight: 0.15, pupilOffset: 0)
        func detect(_ g: FaceGeometry, quality: Double = 0.95) -> Detection {
            Detection(box: CGRect(x: 0.2, y: 0.2, width: 0.14, height: 0.22), points: [], quality: quality,
                      brow: 0.22, eye: ((g.leftEye ?? .nan) + (g.rightEye ?? .nan)) / 2, mouth: 0.01, geometry: g)
        }
        var allEvents: [MotionEvent] = []
        let fps = 25.0
        for i in 0..<500 {
            let t = Double(i) / fps
            var g = neutral
            var q = 0.95
            // 1. Brief 1-frame quality dip at t=1.60 after calibration must NOT force 1.15s re-warmup!
            if i == 40 { q = 0.2 }
            // 2. Smooth 200ms blink at t=2.00..2.20 (0.4s after dip — would be blind in baseline!)
            //    t=2.00: 0%, t=2.04: -32% (rampStart!), t=2.08: -68% (threshold), t=2.12: -62%, t=2.16: -28%, t=2.20: 0%
            if t >= 2.00 && t < 2.20 {
                let w = sin(.pi * pow((t - 2.00) / 0.20, 0.75))
                g.leftEye = 0.10 * (1 - 0.72 * w)
                g.rightEye = 0.10 * (1 - 0.72 * w)
            }
            // 3. Smooth 160ms blink at t=3.20..3.36
            if t >= 3.20 && t < 3.36 {
                let w = sin(.pi * pow((t - 3.20) / 0.16, 0.75))
                g.leftEye = 0.10 * (1 - 0.75 * w)
                g.rightEye = 0.10 * (1 - 0.75 * w)
            }
            // 4. Negative control: 1-frame eye glitch at t=4.40
            if i == 110 { g.leftEye = 0.02; g.rightEye = 0.02 }
            // 5. Head nod at t=6.00..6.40 with opposite-sign recovery overshoot at 6.40..6.64 -> must emit 1 nod!
            if t >= 6.00 && t < 6.40 { g.pitch = -14 * sin(.pi * (t - 6.00) / 0.40) }
            else if t >= 6.40 && t < 6.64 { g.pitch = 12 * sin(.pi * (t - 6.40) / 0.24) }
            // 6. Standard 11-deg smooth head nod at t=8.00..8.40
            if t >= 8.00 && t < 8.40 { g.pitch = -11.0 * sin(.pi * (t - 8.00) / 0.40) }
            // 7. Continuous 4-half-cycle head shake at t=10.00..11.12 -> must emit 1 headShake (not 2)!
            for k in 0..<4 {
                let hs = 10.00 + Double(k) * 0.28
                if t >= hs && t < hs + 0.28 {
                    g.yaw = (k.isMultiple(of: 2) ? 16.0 : -16.0) * sin(.pi * (t - hs) / 0.28)
                }
            }
            // 8. Negative control: two unrelated glances separated by 1.3s stillness (13.0..13.35 & 14.65..15.0)
            if t >= 13.00 && t < 13.35 { g.yaw = 16.0 * sin(.pi * (t - 13.00) / 0.35) }
            if t >= 14.65 && t < 15.00 { g.yaw = -16.0 * sin(.pi * (t - 14.65) / 0.35) }

            allEvents += engine.process([detect(g, quality: q)], at: t).events
        }
        let blinks = allEvents.filter { $0.category == .blink }
        let nods = allEvents.filter { $0.category == .headNod }
        let shakes = allEvents.filter { $0.category == .headShake }
        XCTAssertEqual(blinks.count, 2)
        // Ramp backtracking preserves visible ramp onset (t=2.04) instead of late threshold crossing (t=2.08).
        XCTAssertEqual(try XCTUnwrap(blinks.first?.start), 2.04, accuracy: 0.01)
        XCTAssertEqual(nods.count, 2)
        XCTAssertEqual(try XCTUnwrap(nods.first?.start), 6.04, accuracy: 0.04)
        XCTAssertEqual(shakes.count, 1)
    }

    func testCycleRejectsSingleFrameSpikeAfterHysteresisHoverAcrossDetectors() {
        let engine = MotionEngine()
        let neutral = FaceGeometry(yaw: 0, pitch: 0, roll: 0, leftEye: 0.10, rightEye: 0.10,
                                   leftBrow: 0.22, rightBrow: 0.22, lipWidth: 0.68, lipHeight: 0.15, pupilOffset: 0)
        func detect(_ g: FaceGeometry) -> Detection {
            Detection(box: CGRect(x: 0.2, y: 0.2, width: 0.14, height: 0.22), points: [], quality: 0.95,
                      brow: 0.22, eye: ((g.leftEye ?? .nan) + (g.rightEye ?? .nan)) / 2, mouth: 0.01, geometry: g)
        }
        var emitted: [MotionEvent] = []
        for i in 0..<250 {
            let t = Double(i) / 25.0
            var g = neutral
            // Hover 2 frames inside hysteresis band [0.4*T, T), then 1 single frame >= T, then return.
            // 1. Blink hover (-35%) at i=50,51 then 1-frame spike (-78%) at i=52
            if i == 50 || i == 51 { g.leftEye = 0.065; g.rightEye = 0.065 }
            if i == 52 { g.leftEye = 0.022; g.rightEye = 0.022 }
            // 2. Pitch nod hover (-5.5 deg -> 6.1% < 10%) at i=70,71 then 1-frame spike (-14 deg) at i=72
            if i == 70 || i == 71 { g.pitch = -5.5 }
            if i == 72 { g.pitch = -14.0 }
            // 3. Yaw shake hover (+7 deg) at i=90,91 -> 1-frame spike (+18 deg) at i=92;
            //    and opposing hover (-7 deg) at i=95,96 -> 1-frame spike (-18 deg) at i=97
            if i == 90 || i == 91 { g.yaw = 7.0 }
            if i == 92 { g.yaw = 18.0 }
            if i == 95 || i == 96 { g.yaw = -7.0 }
            if i == 97 { g.yaw = -18.0 }
            // 4. Pupil shift hover (+6%) at i=120,121 then 1-frame spike (+16%) at i=122
            if i == 120 || i == 121 { g.pupilOffset = 0.06 }
            if i == 122 { g.pupilOffset = 0.16 }
            // 5. Lip width hover (+9%) at i=140,141 then 1-frame spike (+25%) at i=142
            if i == 140 || i == 141 { g.lipWidth = 0.68 * 1.09 }
            if i == 142 { g.lipWidth = 0.68 * 1.25 }

            emitted += engine.process([detect(g)], at: t).events
        }
        let facialCycleEvents = emitted.filter {
            [.blink, .headNod, .headShake, .pupilShift, .lipWidth].contains($0.category)
        }
        XCTAssertTrue(facialCycleEvents.isEmpty, "Single-frame spike after hysteresis hover emitted: \(facialCycleEvents)")
    }

    func testAdaptiveThresholdsNeverUndercutBaselineFloorsAndRaiseUnderNoise() {
        let neutral = FaceGeometry(yaw: 0, pitch: 0, roll: 0, leftEye: 0.10, rightEye: 0.10,
                                   leftBrow: 0.22, rightBrow: 0.22, lipWidth: 0.68, lipHeight: 0.15, pupilOffset: 0)
        func detect(_ g: FaceGeometry) -> Detection {
            Detection(box: CGRect(x: 0.2, y: 0.2, width: 0.14, height: 0.22), points: [], quality: 0.95,
                      brow: 0.22, eye: ((g.leftEye ?? .nan) + (g.rightEye ?? .nan)) / 2, mouth: 0.01, geometry: g)
        }
        // Part A: Zero-noise calibration (MAD == 0) must still enforce baseline floors (52% blink, 10 nod, 12 shake).
        let cleanEngine = MotionEngine()
        var cleanEvents: [MotionEvent] = []
        for i in 0..<250 {
            let t = Double(i) / 25.0
            var g = neutral
            // 48% eye closure (< 52% baseline floor) sustained for 4 frames -> must NOT emit blink
            if (50...53).contains(i) { g.leftEye = 0.052; g.rightEye = 0.052 }
            // 8.6-deg pitch (9.55% < 10% baseline floor) sustained for 5 frames -> must NOT emit headNod
            if (80...84).contains(i) { g.pitch = -8.6 }
            // 10.2-deg yaw (11.33% < 12% baseline floor) L-R sustained -> must NOT emit headShake
            if (110...114).contains(i) { g.yaw = 10.2 }
            if (116...120).contains(i) { g.yaw = -10.2 }
            cleanEvents += cleanEngine.process([detect(g)], at: t).events
        }
        XCTAssertTrue(cleanEvents.filter { [.blink, .headNod, .headShake].contains($0.category) }.isEmpty,
                      "Baseline floors were undercut: \(cleanEvents)")

        // Part B: Noisy calibration (high eye MAD = 0.016 -> noiseFloor = 72% > 52%) suppresses 60% jitter
        // while still detecting a genuine 88% blink.
        let noisyEngine = MotionEngine()
        var noisyBlinks: [MotionEvent] = []
        for i in 0..<200 {
            let t = Double(i) / 25.0
            var g = neutral
            if i < 35 {
                let jitter = i.isMultiple(of: 2) ? 0.016 : -0.016
                g.leftEye = 0.10 + jitter
                g.rightEye = 0.10 + jitter
            } else if (60...63).contains(i) {
                // 60% closure (above 52% baseline, below 72% MAD-raised floor) -> suppressed!
                g.leftEye = 0.04; g.rightEye = 0.04
            } else if (100...103).contains(i) {
                // 88% genuine blink (above 72% MAD-raised floor) -> detected!
                g.leftEye = 0.012; g.rightEye = 0.012
            }
            noisyBlinks += noisyEngine.process([detect(g)], at: t).events.filter { $0.category == .blink }
        }
        XCTAssertEqual(noisyBlinks.count, 1)
        XCTAssertEqual(noisyBlinks.first?.start ?? 0, 4.0, accuracy: 0.05)
    }

    func testHandNearFaceCancelsUnconfirmedHysteresisHover() {
        let body = BodyDynamics()
        func makeFrame(_ t: Double, wrist: CGPoint) -> AnalysisFrame {
            let face = FaceSample(id: 1, box: CGRect(x: 0.4, y: 0.15, width: 0.2, height: 0.25),
                                  points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
            let pose = PostureSample(time: t, track: 1, joints: [
                .leftShoulder: CGPoint(x: 0.3, y: 0.65), .rightShoulder: CGPoint(x: 0.7, y: 0.65),
                .leftElbow: CGPoint(x: 0.25, y: 0.55), .leftWrist: wrist
            ], size: CGSize(width: 800, height: 800))!
            return AnalysisFrame(time: t, faces: [face], poses: [pose])
        }
        let far = CGPoint(x: 0.25, y: 0.65)      // dist > 1.0
        let briefNear = CGPoint(x: 0.5, y: 0.46) // dy/h = 0.74 < 0.78
        let hover = CGPoint(x: 0.5, y: 0.505)    // dy/h = 0.92 in hysteresis band 0.78..1.0
        var events: [MotionEvent] = []
        for i in 0...15 {
            let t = Double(i) * 0.2
            let w: CGPoint = (i == 3 || i == 9) ? briefNear : ((4...8).contains(i) ? hover : far)
            events += body.process(makeFrame(t, wrist: w))
        }
        XCTAssertTrue(events.filter { $0.category == .handNearFace }.isEmpty)
    }

    func testAcousticTurnsSeparatesThreeFormantSpeakersAndPreservesSingleSpeakerPitchShift() throws {
        func formantPoints(_ intervals: [(Double, Double, Double, [Float])], duration: Double) -> [VoicePoint] {
            var pts: [VoicePoint] = []
            let total = Int(round(duration * 10))
            for i in 1...total {
                let t = Double(i) / 10.0
                if let seg = intervals.first(where: { t > $0.0 + 1e-6 && t <= $0.1 + 1e-6 }) {
                    pts.append(VoicePoint(time: t, pitchHz: seg.2, levelDB: -22, spectrum: seg.3))
                } else {
                    pts.append(VoicePoint(time: t, pitchHz: nil, levelDB: nil, flags: [.digitalSilence]))
                }
            }
            return pts
        }
        let s1: [Float] = [-8, -7, -4, -15, -9, -11, -21, -15, -22, -32, -35, -40]
        let s2: [Float] = [-11, -8, -7, -14, -21, -16, -10, -19, -15, -26, -30, -36]
        let s3: [Float] = [-12, -18, -8, -6, -16, -19, -18, -10, -15, -15, -24, -30]
        let ref: [(Double, Double, Double, [Float])] = [
            (0.2, 2.4, 110, s1), (2.6, 4.8, 160, s2), (5.0, 7.2, 220, s3),
            (7.4, 9.6, 112, s1), (9.8, 12.0, 158, s2), (12.2, 14.4, 218, s3)
        ]
        let turns = AcousticTurns.analyze(formantPoints(ref, duration: 15.0))
        XCTAssertEqual(Set(turns.compactMap(\.cluster)).count, 3)
        let truth = [
            SpeechInterval(start: 0.2, end: 2.4, speaker: 1),
            SpeechInterval(start: 2.6, end: 4.8, speaker: 2),
            SpeechInterval(start: 5.0, end: 7.2, speaker: 3),
            SpeechInterval(start: 7.4, end: 9.6, speaker: 1),
            SpeechInterval(start: 9.8, end: 12.0, speaker: 2),
            SpeechInterval(start: 12.2, end: 14.4, speaker: 3)
        ]
        let hyp = turns.map { SpeechInterval(start: $0.start, end: $0.end, speaker: $0.cluster ?? 0) }
        let score = try SpeechIntervals.score(reference: truth, hypothesis: hyp, duration: 15.0, anonymous: true)
        XCTAssertLessThan(try XCTUnwrap(score.errorRate), 0.05)

        // Single speaker jumping pitch +6 semitones with same timbre must stay <= 1 cluster.
        let singlePitchJump = formantPoints([(0.2, 4.0, 110, s1), (4.0, 8.0, 160, s1)], duration: 8.5)
        let singleTurns = AcousticTurns.analyze(singlePitchJump)
        XCTAssertLessThanOrEqual(Set(singleTurns.compactMap(\.cluster)).count, 1)
    }
}
