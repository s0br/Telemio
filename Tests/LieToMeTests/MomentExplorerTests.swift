import XCTest
@testable import LieToMe

final class MomentExplorerTests: XCTestCase {
    private func cue(_ start: Double, _ end: Double, _ name: String, _ words: String = "Test") -> TranscriptLine {
        TranscriptLine(start: start, end: end, speaker: name, text: words)
    }

    func testUnionOfCaptionIntervalsAndDistinctSpeakerOverlap() {
        let lines = [
            cue(3, 5, "Sam"), cue(2, 4, "Ava"), cue(1, 2, "Sam"),
            cue(0, 4, "Sam"), cue(3, 3.5, "Lee"), cue(5, 7, "Ava"), cue(1, 8, "")
        ]
        let index = MomentIndex(lines: lines, events: [], marks: [], duration: 8, live: false)
        XCTAssertEqual(index.coverage, [.init(speaker: "Sam", seconds: 5),
                                        .init(speaker: "Ava", seconds: 4),
                                        .init(speaker: "Lee", seconds: 0.5)])
        let timing = index.matches(.timing, query: "")
        XCTAssertEqual(timing.count, 1)
        XCTAssertEqual(timing.first?.time, 2)
        XCTAssertTrue(timing.first?.detail.contains("2.0 s") == true)
        XCTAssertEqual(index.matches(.captions, query: " unLABELLED ").count, 1)
    }

    func testNestedCuesAndGapsDoNotCountLeadingOrTrailingSilence() {
        let lines = [cue(2, 7, "Sam"), cue(3, 4, "Sam"), cue(7.4, 8, "Sam"), cue(8.5, 9, "")]
        let index = MomentIndex(lines: lines, events: [], marks: [], duration: 18, live: false)
        let timing = index.matches(.timing, query: "gap")
        XCTAssertEqual(timing.count, 1)
        XCTAssertEqual(timing.first?.time, 8)
        XCTAssertEqual(index.coverage.first?.seconds ?? 0, 5.6, accuracy: 0.001)
    }

    func testFiltersAndSeekStart() {
        let mark = MomentMark(time: 3.2, label: "Budget cap")
        let event = MotionEvent(track: 5, start: 0.1, end: 0.2, label: "Eyes narrowed", change: -12)
        let index = MomentIndex(lines: [cue(1, 2, "Sam", "Budget proposal")],
                                events: [event], marks: [mark], duration: 5, live: false)
        XCTAssertEqual(index.matches(.all, query: "budget").map(\.time), [1, 3.2])
        XCTAssertEqual(index.matches(.marks, query: "budget").first?.markID, mark.id)
        XCTAssertEqual(index.matches(.motion, query: "track 5").first?.leadIn, 0)
        XCTAssertEqual(index.matches(.all, query: "00:03").first?.leadIn, 2.2)
        XCTAssertEqual(Set(index.rows.map(\.id)).count, index.rows.count)
    }

    func testLiveQuotesCannotGenerateSpeakingEstimates() {
        let lines = [cue(0, 2, "Sam"), cue(1, 3, "Buyer"), cue(8, 9, "Buyer")]
        let index = MomentIndex(lines: lines, events: [], marks: [], duration: 9, live: true)
        XCTAssertTrue(index.matches(.timing, query: "").isEmpty)
        XCTAssertTrue(index.coverage.isEmpty)
        XCTAssertEqual(index.rows.count, 3)
    }

    func testMovementFollowingTranscriptMatchAcrossFilters() {
        let lines = [cue(1, 2, "Sam", "Budget"), cue(3, 4, "Sam", "Budget again")]
        let events = [0.5, 1, 3.5, 8, 8.1].map {
            MotionEvent(track: 7, start: $0, end: $0 + 0.1, label: "Mouth opened", change: 3)
        }
        let index = MomentIndex(lines: lines, events: events, marks: [], duration: 10, live: false)
        XCTAssertTrue(index.matches(.motion, query: "budget").isEmpty)
        XCTAssertEqual(index.matches(.motion, query: "budget", includeFollowing: true).map(\.time),
                       [1, 3.5, 8])
        XCTAssertTrue(index.matches(.motion, query: "missing", includeFollowing: true).isEmpty)
    }

    func testInvalidAndOutOfRangeMeasurementsExcluded() {
        let lines = [cue(-1, 0, "Sam"), cue(0, .nan, "Sam"), cue(0, 1, "Sam", "  "),
                     cue(1, 4, "Sam"), cue(2, 1, "Buyer"), cue(10, 11, "Buyer")]
        let event = MotionEvent(track: 3, start: 1, end: 5, label: "Brow raised", change: 12)
        let index = MomentIndex(lines: lines, events: [event], marks: [.init(time: .infinity, label: "x")],
                                duration: 2, live: false)
        XCTAssertEqual(index.rows.count, 1)
        XCTAssertEqual(index.coverage.first?.seconds, 1)
        XCTAssertTrue(MomentIndex(lines: lines, events: [event], marks: [], duration: 0, live: false).rows.isEmpty)
    }

    func testBookmarkRoundTripRetainsIdentityAndTime() throws {
        var mark = MomentMark(time: 12.25, label: "First")
        let id = mark.id
        mark.label = "Revised"
        let encoded = try JSONEncoder().encode(mark)
        let decoded = try JSONDecoder().decode(MomentMark.self, from: encoded)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded, mark)
    }
}
