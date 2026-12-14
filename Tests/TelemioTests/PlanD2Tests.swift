import XCTest
@testable import Telemio

final class PlanD2Tests: XCTestCase {
    private typealias V = ResearchValidation
    private typealias T = TranscriptValidation

    func testYawnAgreementDiffIncludesOnlyMeasuredPhases() throws {
        let reference = V.Reference(events: [
            .init(category: .yawn, start: 1, participant: "Private", peak: 1.5, recovery: 2.0),
            .init(category: .yawn, start: 3)
        ])
        let detected = [
            MotionEvent(track: 7, start: 1.05, end: 2.2, label: "Sustained opening", change: 80,
                        peakTime: 1.4, confirmation: 1.75, recovery: 2.2),
            MotionEvent(track: 7, start: 4, end: 5, label: "Sustained opening", change: 66)
        ]
        let score = V.score(.yawn, reference: reference, predictions: detected, availableFrames: 3, boxesOnly: false)
        let diff = try XCTUnwrap(score.alignment)
        XCTAssertEqual(score.matched, 1)
        XCTAssertEqual(score.missed, 1)
        XCTAssertEqual(score.falsePositives, 1)
        XCTAssertEqual(try XCTUnwrap(diff[0].peakDeltaMS), -100, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(diff[0].onsetDeltaMS), 50, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(diff[0].confirmationDelayMS), 700, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(diff[0].recoveryDeltaMS), 200, accuracy: 0.001)
        XCTAssertNil(diff[1].observedOnset)
        XCTAssertNil(diff[2].referenceOnset)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(diff), as: UTF8.self).contains("Private"))
        let negative = V.score(.yawn, reference: .init(events: [], categories: [.yawn]),
                               predictions: [], availableFrames: 8, boxesOnly: false)
        XCTAssertNil(negative.precision)
        XCTAssertNil(negative.recall)
        XCTAssertEqual(negative.alignment?.count, 0)
    }

    func testSynchronizedTraceDeduplicatesPosesAndWithholdsAfterCut() throws {
        let trace = [V.Window.Sample(time: 1, y: 0.5), .init(time: 1.1, y: 0.6), .init(time: 3, y: 0.4)]
        let window = V.Window(start: 0, end: 24, track: 1, cycles: 5, referenceTrace: trace)
        var comparison = V.TraceComparator()
        comparison.append(time: 1.04, y: 0.6, reference: trace)
        comparison.append(time: 1.04, y: 0.5, reference: trace)
        comparison.append(time: 3.3, y: 0.4, reference: trace)
        let result = try XCTUnwrap(comparison.report(for: window, cut: false))
        XCTAssertEqual(result.matchedSamples, 1)
        XCTAssertEqual(try XCTUnwrap(result.meanAbsoluteMidpointError), 0.1, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(result.meanAbsoluteTimeErrorMS), 40, accuracy: 1e-7)
        var bench = V.ShoulderBench([window])
        bench.append(AnalysisFrame(time: 0, faces: [], poses: [], sourceEpoch: 0))
        bench.append(AnalysisFrame(time: 12, faces: [], poses: [], sourceEpoch: 1))
        bench.finish()
        let row = try XCTUnwrap(bench.results.first)
        XCTAssertTrue(row.cut)
        XCTAssertEqual(row.referenceCyclesPerMinute, 12.5)
        XCTAssertNil(row.measuredCyclesPerMinute)
        XCTAssertNil(row.absoluteError)
        XCTAssertNil(row.trace?.meanAbsoluteMidpointError)
        XCTAssertNil(row.window.referenceTrace)
        var duplicate = window
        duplicate.referenceTrace = [trace[0], trace[0]]
        XCTAssertThrowsError(try V.Reference(events: [], shoulderWindows: [duplicate]).validate())
    }

    func testSegmentLinksAbstentionsAndEpochBoundaries() throws {
        let first = T.LinkInput.Segment(start: 1, end: 2, epoch: 0, speaker: 1, track: 2)
        let reference = T.LinkInput(schemaVersion: 1, links: [
            first, .init(start: 3, end: 4, epoch: 0, speaker: 2, track: 3),
            .init(start: 5, end: 6, epoch: 1, speaker: 1, track: 2)
        ])
        let observed = T.LinkInput(schemaVersion: 1, links: [
            .init(start: 1.05, end: 1.95, epoch: 0, speaker: 1, track: 2),
            .init(start: 3, end: 4, epoch: 0, speaker: 2),
            .init(start: 5, end: 6, epoch: 0, speaker: 1, track: 2)
        ])
        let result = try T.links(reference: reference, observed: observed)
        XCTAssertEqual(result.realWorldStatus, "BLOCKED")
        XCTAssertEqual(result.segments.matched, 2)
        XCTAssertEqual(result.segments.missed, 1)
        XCTAssertEqual(result.segments.extra, 1)
        XCTAssertEqual(result.speakers.matched, 2)
        XCTAssertEqual(result.links.abstained, 1)
        XCTAssertEqual(result.links.precision, 0.5)
        XCTAssertEqual(try XCTUnwrap(result.links.recall), 1.0 / 3.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(result.alignment.first?.offsetDeltaMS), -50, accuracy: 1e-5)
        XCTAssertThrowsError(try T.links(reference: .init(schemaVersion: 1, links: [first, first]), observed: observed))
        let missing = try T.links(reference: .init(schemaVersion: 1, links: []), observed: observed)
        XCTAssertNil(missing.links.recall)
        XCTAssertNil(missing.onsetErrorMS)
    }

    func testCaptionEditsAndAnonymizedDiff() throws {
        let reference = [TranscriptLine(start: 1, end: 2, speaker: "Private", text: "one two three"),
                         TranscriptLine(start: 4, end: 5, speaker: "Private", text: "four")]
        let observed = [TranscriptLine(start: 1.2, end: 2, speaker: "Private", text: "one changed three")]
        let result = try T.captions(reference: reference, observed: observed)
        XCTAssertEqual(result.wordErrors, 2)
        XCTAssertEqual(result.deletions, 1)
        XCTAssertEqual(result.substitutions, 1)
        XCTAssertEqual(result.insertions, 0)
        XCTAssertEqual(result.alignment.count, 2)
        XCTAssertNil(result.alignment.last?.observed)
        let serialized = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertFalse(serialized.contains("Private"))
        XCTAssertFalse(serialized.contains("changed"))
    }

    private var lines: [TranscriptLine] {
        [.init(start: 1, end: 2, speaker: "Private", text: "I am interested in the pilot."),
         .init(start: 3, end: 4, speaker: "Private", text: "I'm not annoyed."),
         .init(start: 5, end: 6, speaker: "Private", text: "I might be frustrated.")]
    }

    func testWordingOnlyCountsExplicitPositiveAndNegativeTurns() throws {
        let input = T.WordingInput(schemaVersion: 1, wording: [
            .init(turn: 0, labels: [.interested]), .init(turn: 1, labels: []), .init(turn: 2, labels: [])
        ])
        let result = try T.wording(lines, labels: input)
        XCTAssertEqual(result.expressed.matched, 1)
        XCTAssertEqual(result.expressed.extra, 0)
        XCTAssertEqual(result.expressed.recall, 1)
        XCTAssertEqual(result.realWorldStatus, "BLOCKED")
        XCTAssertNil(result.accepted)
    }

    func testReviewedCorrectionsNeverInflateExtractorScore() throws {
        let input = T.WordingInput(schemaVersion: 1, wording: [.init(turn: 0, labels: [.curious])],
                                   accepted: [.init(turn: 0, labels: [.curious])])
        let result = try T.wording(lines, labels: input)
        XCTAssertEqual(result.expressed.missed, 1)
        XCTAssertEqual(result.expressed.extra, 1)
        XCTAssertEqual(result.expressed.matched, 0)
        XCTAssertEqual(result.changedTurns, 1)
        XCTAssertEqual(result.accepted?.matched, 1)
        var invalid = input
        invalid.accepted = [.init(turn: 1, labels: [])]
        XCTAssertThrowsError(try T.wording(lines, labels: invalid))
    }
}
