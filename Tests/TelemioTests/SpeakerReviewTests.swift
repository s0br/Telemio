import XCTest
@testable import Telemio

final class SpeakerReviewTests: XCTestCase {
    private let cues = [
        TranscriptLine(start: 0, end: 1, speaker: "", text: "One"),
        TranscriptLine(start: 1, end: 2, speaker: "", text: "Two"),
        TranscriptLine(start: 2, end: 3, speaker: "Pat", text: "Three"),
        TranscriptLine(start: 3, end: 4, speaker: "", text: "Four")
    ]
    private let turns = [AcousticTurn(start: 0, end: 4, cluster: 1, confidence: 0.9)]

    func testOnlyConfirmedCuesChangeAndUndoRestoresPriorChoice() throws {
        var review = SpeakerLabelReview(lines: cues, turns: turns, names: [1: "Lee"])
        XCTAssertEqual(review.indexes, [0, 1, 3])
        XCTAssertNil(review.confirmed(ifUnchanged: cues))
        XCTAssertFalse(review.canUndo)
        review.choose(.accepted, at: 2)
        review.choose(.accepted, at: -1)
        XCTAssertFalse(review.canUndo)
        review.choose(.accepted, at: 0)
        review.choose(.rejected, at: 1)
        review.choose(.accepted, at: 1)
        XCTAssertEqual(review.accepted, [0, 1])
        review.undo()
        XCTAssertEqual(review.choice(1), .rejected)
        XCTAssertEqual(review.choice(3), .pending)
        let approved = try XCTUnwrap(review.confirmed(ifUnchanged: cues))
        XCTAssertEqual(approved.map(\.speaker), ["Lee", "", "Pat", ""])
        XCTAssertEqual(approved.map(\.text), cues.map(\.text))
        XCTAssertEqual(approved.map(\.start), cues.map(\.start))
        XCTAssertEqual(approved.map(\.end), cues.map(\.end))
        XCTAssertNil(review.confirmed(ifUnchanged: approved))
        review.undo()
        review.undo()
        review.undo()
        XCTAssertFalse(review.canUndo)
        XCTAssertNil(review.confirmed(ifUnchanged: cues))
    }

    func testBadCoverageAndOverlapAbstain() {
        for bad in [
            [AcousticTurn(start: 0, end: 0.64, cluster: 1, confidence: 1)],
            [AcousticTurn(start: 0, end: 1, cluster: 1, confidence: .infinity)],
            [AcousticTurn(start: 0, end: 1, cluster: 1, confidence: 0.42)],
            [AcousticTurn(start: 0, end: 0.5, cluster: 1, confidence: 1),
             AcousticTurn(start: 0.1, end: 0.6, cluster: 1, confidence: 1)]
        ] {
            let review = SpeakerLabelReview(lines: cues, turns: bad, names: [1: "Sam"])
            XCTAssertTrue(review.indexes.isEmpty)
        }
        XCTAssertTrue(SpeakerLabelReview(lines: cues, turns: turns, names: [1: "A\nB"]).indexes.isEmpty)
        let overlap = TranscriptLine(start: 0.5, end: 2.5, speaker: "Pat", text: "Talk over")
        XCTAssertEqual(SpeakerLabelReview(lines: cues + [overlap], turns: turns, names: [1: "Lee"]).indexes, [3])
    }
}
