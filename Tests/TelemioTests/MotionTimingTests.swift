import CMotion
import XCTest
@testable import Telemio

final class MotionTimingTests: XCTestCase {
    typealias V = ResearchValidation

    private func face(_ id: Int, x: Double = 0.15, calibrated: Bool = true) -> FaceSample {
        FaceSample(id: id, box: CGRect(x: x, y: 0.2, width: 0.18, height: 0.25), points: [],
                   quality: 0.9, brow: nil, eye: nil, mouth: calibrated ? 0 : nil,
                   dynamics: FaceDynamics(blinkEligible: calibrated))
    }

    private func event(_ start: Double, epoch: UInt64 = 7) -> MotionEvent {
        MotionEvent(track: 2, start: start, end: start + 0.1, label: "Blink", change: -50,
                    peakTime: start + 0.05, category: .blink, sourceEpoch: epoch, recovery: start + 0.1)
    }

    func testRustBridgeConfirmsPeakAndNeverBridgesCuts() throws {
        XCTAssertEqual(MemoryLayout<TelemioReading>.size, 24)
        XCTAssertEqual(MemoryLayout<TelemioSample>.size, 80)
        XCTAssertEqual(MemoryLayout<TelemioEventTiming>.size, 32)
        let engine = MotionEngine()
        func observe(_ time: Double, _ value: Double) -> (frame: AnalysisFrame, events: [MotionEvent]) {
            engine.process([Detection(box: face(1).box, points: [], quality: 0.9,
                                      brow: value, eye: 0.1, mouth: 0.03)], at: time)
        }
        for tick in 0...12 { XCTAssertTrue(observe(Double(tick) / 10, 0.2).events.isEmpty) }
        XCTAssertTrue(observe(1.30, 0.24).events.isEmpty)
        XCTAssertTrue(observe(1.33, 0.29).events.isEmpty)
        let confirmed = observe(1.37, 0.24)
        let marker = try XCTUnwrap(confirmed.events.first)
        XCTAssertEqual(marker.category, .brow)
        XCTAssertEqual(marker.modality, .face)
        XCTAssertEqual(marker.onset, 1.30)
        XCTAssertEqual(marker.peakTime, 1.33)
        XCTAssertEqual(marker.confirmation, 1.37)
        XCTAssertEqual(marker.sourceEpoch, confirmed.frame.sourceEpoch)
        XCTAssertNil(marker.recovery)
        engine.resetTracks()
        let replacement = observe(1.4, 0.3)
        XCTAssertTrue(replacement.events.isEmpty)
        XCTAssertNotEqual(marker.sourceEpoch, replacement.frame.sourceEpoch)
    }

    func testLegacyEventAndTwoClocksExcludePrematureAIAndSearchContext() throws {
        let legacy = Data(#"{"track":2,"start":3,"end":3.1,"label":"Blink","change":-50}"#.utf8)
        var value = try JSONDecoder().decode(MotionEvent.self, from: legacy)
        XCTAssertEqual(value.confirmation, 3.1)
        XCTAssertEqual(value.category, .blink)
        XCTAssertNil(value.peakTime)
        value.confirmation = 3.5
        let decoded = try JSONDecoder().decode(MotionEvent.self, from: JSONEncoder().encode(value))
        XCTAssertFalse(decoded.isConfirmed(through: 3.49))
        let hidden = CorrelationEngine(lines: [], events: [decoded], voice: [], milestones: [], through: 3.49)
        XCTAssertTrue(hidden.cues.isEmpty)
        XCTAssertNil(AssistantSignals(lines: [], completeSelection: true, events: [decoded], voice: [],
                                      milestones: [], through: 3.49, seconds: 5, live: false))
        let visible = CorrelationEngine(lines: [], events: [decoded], voice: [], milestones: [], through: 3.5)
        XCTAssertEqual(visible.cues.first?.confirmation, 3.5)
        XCTAssertEqual(visible.cues.first?.category, .blink)
        let overview = MomentIndex(lines: [], events: [decoded], marks: [], duration: 8, live: false)
        XCTAssertEqual(overview.matches(.motion, query: "").map(\.time), [3])
    }

    func testVisualQueriesNeverJoinTwoSourceEpochs() {
        let head = event(1)
        var pose = MotionEvent(track: 2, start: 1.2, end: 1.3, label: "Left wrist near face",
                               change: -20, category: .handNearFace, sourceEpoch: 8)
        func results() -> [CorrelationEngine.Match] {
            CorrelationEngine(lines: [], events: [head, pose], voice: [], milestones: [])
                .search(.init("blink + posture"))
        }
        XCTAssertTrue(results().isEmpty)
        pose.sourceEpoch = 7
        XCTAssertEqual(results().count, 1)
    }

    func testIndependentTileAlignmentAbstainsOnAmbiguityAndRespectsEpoch() throws {
        let tile = V.Tile(x: 0, y: 0, width: 0.45, height: 1)
        let label = V.Label(category: .blink, start: 1.03, tile: tile)
        try V.Reference(events: [label]).validate(duration: 2)
        func aligned(_ faces: [FaceSample]) -> V.Reference {
            var map = V.Alignment([label])
            map.append(AnalysisFrame(time: 1, faces: faces, sourceEpoch: 7))
            map.append(AnalysisFrame(time: 1.08, faces: [face(15)], sourceEpoch: 8))
            return V.Reference(events: map.labels)
        }
        let resolved = aligned([face(9, x: 0.7), face(2)])
        let score = V.score(.blink, reference: resolved, predictions: [event(1.01), event(1.03, epoch: 8)],
                            availableFrames: 12, boxesOnly: false, coverage: .init(calibratedSeconds: 30))
        XCTAssertEqual(score.matched, 1)
        XCTAssertEqual(score.falsePositivesPerEligibleMinute, 2)
        XCTAssertEqual(try XCTUnwrap(score.p50AbsoluteOnsetErrorMS), 20, accuracy: 0.001)
        let ambiguous = V.score(.blink, reference: aligned([face(2), face(8)]),
                                predictions: [event(1)], availableFrames: 12, boxesOnly: false)
        XCTAssertEqual(ambiguous.unmappedLabels, 1)
        XCTAssertNil(ambiguous.recall)
        XCTAssertThrowsError(try V.Reference(events: [.init(category: .blink, start: 1, track: 2, tile: tile)]).validate())
    }

    func testCoverageCountsOnlyDistinctPoseTimesAndContinuousCalibration() throws {
        var hand = V.CoverageCounter(.handNearFace)
        var blink = V.CoverageCounter(.blink)
        for t in [0.0, 0.1, 0.2, 0.3, 1.0] {
            let pose = try XCTUnwrap(PostureSample(time: t < 0.2 ? 0 : t < 0.4 ? 0.2 : 1, track: 2, joints: [
                .leftShoulder: CGPoint(x: 0.2, y: 0.65), .rightShoulder: CGPoint(x: 0.6, y: 0.65),
                .leftElbow: CGPoint(x: 0.1, y: 0.7), .leftWrist: CGPoint(x: 0.3, y: 0.4)
            ], size: CGSize(width: 640, height: 480)))
            let frame = AnalysisFrame(time: t, faces: [face(2, calibrated: t != 0.2)], poses: [pose])
            hand.append(frame)
            blink.append(frame)
        }
        XCTAssertEqual(hand.report.distinctPoseObservations, 3)
        XCTAssertEqual(hand.report.calibratedSeconds, 0.2, accuracy: 0.001)
        XCTAssertEqual(blink.report.tracks.first?.abstainedFrames, 1)
        XCTAssertEqual(blink.report.calibratedSeconds, 0.1, accuracy: 0.001)
        let unlabelled = V.score(.blink, reference: .init(events: [.init(category: .headNod, start: 1)]),
                                 predictions: [], availableFrames: 4, boxesOnly: false)
        XCTAssertEqual(unlabelled.status, "unlabelled")
        XCTAssertNil(unlabelled.falsePositivesPerEligibleMinute)
    }

    func testReviewerAgreementUsesOnlyBlindLabelsAndRejectsOverlappingConditions() throws {
        let labels = [V.Label(category: .blink, start: 1), .init(category: .blink, start: 1.15)]
        let reviewers = V.Reviewers(first: labels, second: [.init(category: .blink, start: 1.1)])
        let report = reviewers.agreement(for: .blink, tolerance: 0.2)
        XCTAssertEqual(report.matched, 1)
        XCTAssertEqual(try XCTUnwrap(report.onsetF1), 2.0 / 3.0, accuracy: 0.001)
        XCTAssertNil(reviewers.agreement(for: .headNod, tolerance: 0.2).onsetF1)
        let invalid = V.Reference(events: labels, conditions: [
            .init(kind: .speech, start: 0, end: 3), .init(kind: .cut, start: 2, end: 5)])
        XCTAssertThrowsError(try invalid.validate())
    }
}
