import XCTest
@testable import Telemio

final class TranscriptValidationTests: XCTestCase {
    typealias Labels = TranscriptValidation.GoalLabels

    let turns = [
        TranscriptLine(start: 1, end: 2, speaker: "Lee", text: "Could you send the proposal by Monday?"),
        TranscriptLine(start: 3, end: 4, speaker: "Ari", text: "Yes, I can."),
        TranscriptLine(start: 5, end: 6, speaker: "Ari", text: "Actually, make that Wednesday instead.")
    ]

    func testCaptionMetricsDetectSubstitutionMissingLastAndOverlap() throws {
        let words = [
            TranscriptLine(start: 0, end: 1, speaker: "", text: "ONE two"),
            TranscriptLine(start: 1, end: 2, speaker: "", text: "three")
        ]
        let cue = TranscriptLine(start: 0.125, end: 0.75, speaker: "", text: "One, three.")
        let report = try TranscriptValidation.captions(reference: words, observed: [cue])
        XCTAssertEqual(report.referenceWords, 3)
        XCTAssertEqual(report.wordErrors, 1)
        XCTAssertEqual(report.wordErrorRate, 1.0/3.0)
        XCTAssertEqual(report.missingCues, 1)
        XCTAssertTrue(report.missingFinalCue)
        XCTAssertEqual(report.onsetErrorMS?.mean, 125)
        XCTAssertEqual(report.offsetErrorMS?.mean, 250)
        let repeated = try TranscriptValidation.captions(reference: [cue], observed: [cue,cue])
        XCTAssertEqual(repeated.overlappingDuplicates, 1)
        XCTAssertEqual(repeated.extraCues, 1)
        XCTAssertEqual(repeated.unassignedSeconds, 0.625)
        XCTAssertThrowsError(try TranscriptValidation.captions(reference: [], observed: [cue]))
    }

    func testRoleMappedCheckpointsAndPrivacy() throws {
        let checkpoints = Labels(schemaVersion: 1, sellers: ["Lee"], buyers: ["Ari"], checks: [
            .init(through: 6, preset: 0, expected: .accepted, owner: "Ari", deadline: "Wednesday", turns: [0,1,2], corrected: true),
            .init(through: 2, preset: 0, expected: .proposed, turns: [0], corrected: false)])
        let report = try TranscriptValidation.coaching(turns, labels: checkpoints)
        let result = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(result.exactStage, 2)
        XCTAssertEqual(result.ownerExact, 1)
        XCTAssertEqual(result.dateExact, 1)
        XCTAssertEqual(result.evidenceExact, 2)
        XCTAssertEqual(result.precision, 1)
        XCTAssertEqual(result.recall, 1)
        XCTAssertEqual(result.correctionRate, 0.5)
        let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        for forbidden in ["Lee", "Ari", "Wednesday", "proposal"] { XCTAssertFalse(encoded.contains(forbidden)) }
    }

    func testNoPositiveDenominatorAndNoFutureReferences() throws {
        func score(_ nums: [Int], _ buyers: [String] = ["Ari"]) throws -> TranscriptValidation.CoachingScore {
            try TranscriptValidation.coaching(turns, labels: .init(schemaVersion: 1, sellers: ["Lee"], buyers: buyers,
                checks: [.init(through: 1, preset: 0, expected: .open, turns: nums)]))
        }
        let empty = try XCTUnwrap(score([]).groups.first)
        XCTAssertNil(empty.recall)
        XCTAssertNil(empty.precision)
        XCTAssertNil(empty.correctionRate)
        XCTAssertThrowsError(try score([0]))
        XCTAssertThrowsError(try score([-1]))
        XCTAssertThrowsError(try score([], ["Lee"]))
        XCTAssertThrowsError(try score([], ["Unknown"]))
    }
}
