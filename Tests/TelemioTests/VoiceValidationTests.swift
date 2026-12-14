import XCTest
@testable import Telemio

final class VoiceValidationTests: XCTestCase {
    typealias Span = SpeechInterval
    typealias Window = MouthSynchronization.Window

    func testGlobalSpeakerPermutationAndCorrection() throws {
        let truth = [Span(start: 0, end: 2, speaker: 1), Span(start: 1, end: 4, speaker: 2)]
        let guess = [Span(start: 0, end: 2, speaker: 7), Span(start: 2, end: 3, speaker: 0),
                     Span(start: 3, end: 5, speaker: 5)]
        let before = try SpeechIntervals.score(reference: truth, hypothesis: guess, duration: 5, anonymous: true)
        XCTAssertEqual(before.referenceSeconds, 5)
        XCTAssertEqual(before.hypothesisSeconds, 5)
        XCTAssertEqual(before.overlapSeconds, 1)
        XCTAssertEqual(before.missSeconds, 1)
        XCTAssertEqual(before.unassignedSeconds, 1)
        XCTAssertEqual(before.falseAlarmSeconds, 1)
        XCTAssertEqual(before.confusionSeconds, 1)
        XCTAssertEqual(before.errorRate, 0.6)
        let after = try SpeechIntervals.score(reference: truth, hypothesis: truth, duration: 5, anonymous: false)
        XCTAssertEqual(after.errorRate, 0)
        // Mapping separately per turn would incorrectly score a merged speaker as perfect.
        let merged = try SpeechIntervals.score(reference: truth, hypothesis: [.init(start: 0, end: 4, speaker: 8)],
                                               duration: 4, anonymous: true)
        XCTAssertEqual(merged.confusionSeconds, 1)
        XCTAssertEqual(merged.missSeconds, 1)
        let corrected = [Span(start: 0, end: 2, speaker: 2), Span(start: 1, end: 4, speaker: 1)]
        let swapped = try SpeechIntervals.score(reference: truth, hypothesis: corrected, duration: 4, anonymous: false)
        XCTAssertEqual(swapped.confusionSeconds, 3)
    }

    func testSilenceAndMalformedLabels() throws {
        let row = Span(start: 0, end: 0.125, speaker: 1)
        let empty = try SpeechIntervals.score(reference: [], hypothesis: [row], duration: 1, anonymous: true)
        XCTAssertNil(empty.errorRate)
        XCTAssertEqual(empty.falseAlarmSeconds, 0.125)
        for rows in [[row, row], [Span(start: -1, end: 0.5, speaker: 1)],
                     [Span(start: 0.4, end: 0.8, speaker: 0)], [Span(start: 0, end: 2, speaker: 1)]] {
            XCTAssertThrowsError(try SpeechIntervals.score(reference: rows, hypothesis: [], duration: 1, anonymous: true))
        }
        for window in [Window(start: 0, end: 13), Window(start: 1, end: 1.5),
                       Window(start: 0, end: 4, target: .init(x: -1, y: 0.5))] {
            XCTAssertThrowsError(try MouthSynchronization(window: window, audio: []))
        }
    }

    private func sample(lag: Int, cut: Bool = false, two: Bool = false, still: Bool = false,
                        low: Bool = false, swapped: Bool = false, exclude: Bool = false,
                        target: Window.Point? = .init(x: 0.25, y: 0.25)) throws -> MouthSynchronization {
        let w = Window(start: 0, end: 4, target: target, exclude: exclude)
        let activity = [1,0,1,1,0,0,0,1,0,1, 0,1,0,0,1,1,0,0,0,1,
                        0,0,1,0,0,1,1,1,0,0, 1,0,1,1,1,1,0,0,1,0]
        var points: [VoicePoint] = []
        for i in activity.indices {
            let active = activity[i] == 1
            points.append(VoicePoint(time: Double(i+1) / 10, pitchHz: active ? 170 : nil,
                                     levelDB: active ? -20 : -60))
        }
        var sync = try MouthSynchronization(window: w, audio: points[...])
        for i in activity.indices {
            let j = i - lag
            let opening = !still && activity.indices.contains(j) && activity[j] == 1 ? 8.0 : 0.1
            func tile(_ id: Int, _ x: CGFloat) -> FaceSample {
                FaceSample(id: id, box: CGRect(x: x, y: 0.1, width: 0.3, height: 0.3), points: [.zero],
                           quality: low ? 0.3 : 0.9, brow: nil, eye: nil, mouth: nil,
                           dynamics: FaceDynamics(lipGap: opening))
            }
            var faces = [tile(swapped && i >= 20 ? 3 : 1, 0.1)]
            if two { faces.append(tile(2, 0.6)) }
            sync.observe(.init(time: Double(i) / 10, faces: faces), cut: cut && i == 20)
        }
        return sync
    }

    func testLagBoundAndAbstentions() throws {
        for lag in [-3, -2, 0, 1, 3] {
            guard case .candidate(let box, let ms) = try sample(lag: lag).result() else {
                XCTFail("Missing bounded candidate for lag \(lag)"); continue
            }
            XCTAssertTrue(box.contains(CGPoint(x: 0.25, y: 0.25)))
            XCTAssertEqual(ms, lag * 100)
        }
        let rejected = try [sample(lag: 0, cut: true), sample(lag: 0, two: true), sample(lag: 0, still: true),
                            sample(lag: 0, low: true), sample(lag: 0, swapped: true),
                            sample(lag: 0, exclude: true), sample(lag: 6)]
        for match in rejected {
            if case .candidate = match.result() { XCTFail("Expected unknown") }
        }
    }

    func testGeometryTruthNotUsedToSelectOrInflatePrecision() throws {
        var summary = MouthSynchronization.Summary()
        summary.record(try sample(lag: 2))
        summary.record(try sample(lag: -1, target: nil))
        summary.record(try sample(lag: 0, still: true))
        summary.record(try sample(lag: 0, exclude: true))
        XCTAssertEqual(summary.windows, 4)
        XCTAssertEqual(summary.excluded, 1)
        XCTAssertEqual(summary.candidates, 2)
        XCTAssertEqual(summary.abstentions, 1)
        XCTAssertEqual(summary.correct, 1)
        XCTAssertEqual(summary.precision, 0.5)
        XCTAssertEqual(summary.coverage, 2.0 / 3)
        XCTAssertEqual(summary.meanSignedLagMS, 50)
    }
}
