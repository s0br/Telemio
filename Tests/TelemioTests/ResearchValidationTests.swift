import XCTest
@testable import Telemio

final class ResearchValidationTests: XCTestCase {
    private typealias Validation = ResearchValidation

    private func event(_ t: Double, _ label: String = "Blink", track: Int = 1) -> MotionEvent {
        MotionEvent(track: track, start: t, end: t + 0.16, label: label, change: -60)
    }

    func testIndependentReviewersNeedSameTileEvenWhenOnsetsAreIdentical() throws {
        // One quarter tile nested in half a screen has exactly 0.5 intersection over union.
        let left = Validation.Tile(x: 0, y: 0, width: 0.5, height: 1)
        let nested = Validation.Tile(x: 0, y: 0, width: 0.25, height: 1)
        let right = Validation.Tile(x: 0.5, y: 0, width: 0.5, height: 1)
        let reviewers = Validation.Reviewers(first: [
            .init(category: .blink, start: 1, tile: left),
            .init(category: .blink, start: 2, tile: left)
        ], second: [
            .init(category: .blink, start: 1, tile: right),
            .init(category: .blink, start: 2, tile: right),
            .init(category: .blink, start: 2.05, tile: nested)
        ])
        let agreement = reviewers.agreement(for: .blink, tolerance: 0.1)
        XCTAssertEqual(agreement.matched, 1)
        XCTAssertEqual(agreement.onsetF1, 0.4)
        XCTAssertEqual(try XCTUnwrap(agreement.meanAbsoluteDifferenceMS), 50, accuracy: 1e-6)
    }

    func testOnsetsUseDisjointPairsAndDefinedDenominators() throws {
        let reference = Validation.Reference(events: [
            .init(category: .blink, start: 2), .init(category: .blink, start: 1),
            .init(category: .blink, start: 3)
        ], toleranceSeconds: 0.2)
        let score = Validation.score(.blink, reference: reference,
            predictions: [event(2.2), event(0.9), event(2.9, "Sustained opening"), event(2.2), event(5)],
            availableFrames: 400, boxesOnly: false)
        XCTAssertEqual(score.referenceCount, 3)
        XCTAssertEqual(score.predictions, 4)
        XCTAssertEqual(score.matched, 2)
        XCTAssertEqual(score.falsePositives, 2)
        XCTAssertEqual(score.missed, 1)
        XCTAssertEqual(score.precision, 0.5)
        XCTAssertEqual(try XCTUnwrap(score.recall), 2.0 / 3.0, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(score.meanAbsoluteOnsetErrorMS), 150, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(score.signedOnsetBiasMS), 50, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(score.p95AbsoluteOnsetErrorMS), 200, accuracy: 1e-6)
    }

    func testOnePredictionCannotCoverTwoLabelsOrMatchAnotherTrack() {
        let labels = Validation.Reference(events: [
            .init(category: .handNearFace, start: 0.9, track: 3),
            .init(category: .handNearFace, start: 1.1, track: 3)
        ])
        let score = Validation.score(.handNearFace, reference: labels,
            predictions: [event(1, "Left wrist near face", track: 3), event(1.05, "Right wrist near face", track: 9)],
            availableFrames: 77, boxesOnly: false)
        XCTAssertEqual(score.matched, 1)
        XCTAssertEqual(score.falsePositives, 1)
        XCTAssertEqual(score.missed, 1)
        XCTAssertTrue(score.trackSpecific)
    }

    func testUnsupportedIsDistinctFromNoMatchesOrNegativeControl() {
        let labels = Validation.Reference(events: [.init(category: .blink, start: 1)])
        let fallback = Validation.score(.blink, reference: labels, predictions: [], availableFrames: 1, boxesOnly: true)
        XCTAssertEqual(fallback.status, "unsupported")
        XCTAssertNil(fallback.recall)
        XCTAssertNil(fallback.missed)
        let absent = Validation.score(.handNearFace, reference: labels, predictions: [], availableFrames: 0, boxesOnly: false)
        XCTAssertEqual(absent.status, "unsupported")
        let complete = Validation.score(.blink, reference: labels, predictions: [], availableFrames: 10, boxesOnly: false)
        XCTAssertEqual(complete.recall, 0)
        XCTAssertNil(complete.precision)
        XCTAssertNil(complete.meanAbsoluteOnsetErrorMS)
        let negative = Validation.score(.blink, reference: .init(events: [], categories: [.blink]),
                                         predictions: [event(1)], availableFrames: 10, boxesOnly: false)
        XCTAssertNil(negative.recall)
        XCTAssertEqual(negative.precision, 0)
        XCTAssertEqual(negative.falsePositives, 1)
    }

    func testOnlyObservedHeadAndOpeningMarkersAreEligible() {
        let labels = Validation.Reference(events: [.init(category: .yawn, start: 1)])
        let score = Validation.score(.yawn, reference: labels,
            predictions: [event(1, "Mouth opened"), event(1, "Sustained opening"), event(1, "Mouth opening cycle")],
            availableFrames: 100, boxesOnly: false)
        XCTAssertEqual(score.predictions, 1)
        XCTAssertEqual(score.matched, 1)
        XCTAssertTrue(score.comparison?.contains("Exploratory") == true)
        XCTAssertTrue(Validation.Category.headMovement.accepts(event(0, "Head shake cue · % of 90°")))
        XCTAssertTrue(Validation.Category.headMovement.accepts(event(0, "Head nod cue · % of 90°")))
        XCTAssertFalse(Validation.Category.headShake.accepts(event(0, "Head nod cue · % of 90°")))
    }

    func testRejectUnusableOrAmbiguousAnnotations() throws {
        let raw = #"{"events":[{"category":"blink","start":1.1,"track":2}],"categories":["blink","headShake"],"toleranceSeconds":0.12}"#
        let valid = try JSONDecoder().decode(Validation.Reference.self, from: Data(raw.utf8))
        XCTAssertNoThrow(try valid.validate(duration: 2))
        XCTAssertEqual(valid.requested, [.blink, .headShake])
        XCTAssertThrowsError(try valid.validate(duration: 1))
        XCTAssertThrowsError(try Validation.Reference(events: []).validate())
        XCTAssertThrowsError(try Validation.Reference(events: [.init(category: .blink, start: .nan)]).validate())
        XCTAssertThrowsError(try Validation.Reference(events: [], categories: [.blink], toleranceSeconds: 3).validate())
        XCTAssertThrowsError(try Validation.Reference(events: valid.events, categories: [.headShake]).validate())
        XCTAssertThrowsError(try Validation.Reference(events: valid.events + [.init(category: .blink, start: 3)]).validate())
        let overlapping: [Validation.Window] = [.init(start: 0, end: 25, track: 1, cycles: 4),
                                                  .init(start: 20, end: 45, track: 1, cycles: 6)]
        XCTAssertThrowsError(try Validation.Reference(events: [], shoulderWindows: overlapping).validate())
    }

    func testShoulderWindowsCompareVisibleCyclesAndDoNotFillInMissingData() throws {
        var bench = Validation.ShoulderBench([
            .init(start: 0, end: 25, track: 1, cycles: 6.25),
            .init(start: 30, end: 55, track: 1, cycles: 7)
        ])
        let face = FaceSample(id: 1, box: CGRect(x: 0.4, y: 0.2, width: 0.2, height: 0.3),
                              points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        for tick in 0...125 {
            let t = Double(tick) / 5
            let y = 0.65 + 0.005 * sin(t * 2 * Double.pi * 15 / 60)
            let pose = try XCTUnwrap(PostureSample(time: t, track: 1, joints: [
                .leftShoulder: CGPoint(x: 0.65, y: y), .rightShoulder: CGPoint(x: 0.35, y: y)
            ], size: CGSize(width: 1280, height: 720)))
            bench.append(.init(time: t, faces: [face], poses: [pose]))
        }
        bench.finish()
        XCTAssertEqual(bench.results.count, 2)
        XCTAssertEqual(bench.results[0].referenceCyclesPerMinute, 15)
        XCTAssertEqual(try XCTUnwrap(bench.results[0].measuredCyclesPerMinute), 15, accuracy: 0.5)
        XCTAssertLessThanOrEqual(try XCTUnwrap(bench.results[0].absoluteError), 0.5)
        XCTAssertNil(bench.results[1].measuredCyclesPerMinute)
        XCTAssertNil(bench.results[1].absoluteError)
    }
}
