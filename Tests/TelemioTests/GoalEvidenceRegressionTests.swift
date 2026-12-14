import XCTest
@testable import Telemio

/// Scripted dialogue tests for the recording coach, separate from real-call benchmarks.
final class GoalEvidenceRegressionTests: XCTestCase {
    private func turn(_ end: Double, _ speaker: String, _ text: String) -> TranscriptLine {
        TranscriptLine(start: end - 1, end: end, speaker: speaker, text: text)
    }

    private func review(_ lines: [TranscriptLine], through: Double = .infinity,
                        goal: String = "Agree a next step") -> CoachSnapshot {
        MeetingCoach.snapshot(lines: lines, at: through, goal: goal, mySpeaker: "Lee",
                              sellers: ["Chris"], buyers: ["Ari", "Mo"])
    }

    func testOwnerCorrectsDeadlineThenWithdrawsAndRewindExcludesFutureTurns() throws {
        let lines = [
            turn(2, "Lee", "Could you send the proposal by Monday?"),
            turn(4, "Ari", "Yes, I can."),
            turn(6, "Ari", "Actually, make that Wednesday instead."),
            turn(8, "Ari", "I can't send the proposal after all.")
        ]
        let withdrawn = try XCTUnwrap(review(lines).commitment)
        XCTAssertEqual(withdrawn.stage, .declined)
        XCTAssertEqual(withdrawn.owner, "")
        XCTAssertEqual(withdrawn.deadline, "")
        XCTAssertEqual(withdrawn.evidence.compactMap { $0.resolve(in: lines) }, lines)
        let corrected = try XCTUnwrap(review(lines, through: 6).commitment)
        XCTAssertEqual(corrected.stage, .accepted)
        XCTAssertEqual(corrected.owner, "Ari")
        XCTAssertEqual(corrected.deadline, "Wednesday")
        XCTAssertEqual(corrected.evidence.map(\.end), [2, 4, 6])
        XCTAssertEqual(review(lines, through: 5.99).commitment?.deadline, "Monday")
        XCTAssertEqual(review(lines, through: 3.99).commitment?.stage, .proposed)
    }

    func testCorrectionCannotCrossSpeakersTopicsOrLongPauses() {
        let base = turn(2, "Ari", "I'll send the contract on Tuesday.")
        let correction = "Actually, make that Monday."
        for extra in [[turn(4, "Mo", correction)], [turn(4, "Guest", correction)],
                      [turn(4, "Lee", correction)], [turn(36, "Ari", correction)],
                      [turn(4, "Ari", "My flight is on Tuesday."), turn(6, "Ari", correction)],
                      [turn(4, "Ari", "Actually, make that Monday's agenda.")]] {
            let step = review([base] + extra).commitment
            XCTAssertEqual(step?.deadline, "Tuesday")
            XCTAssertEqual(step?.evidence, [SalesAnchor(base)])
        }
    }

    func testChangingJointDateRequiresFreshAgreement() throws {
        for speaker in ["Lee", "Ari"] {
            let lines = [turn(2, "Lee", "Can we meet Friday at 10?"),
                         turn(4, "Ari", "That works for us."),
                         turn(6, speaker, "Actually, make that Monday at 11.")]
            let result = review(lines)
            let step = try XCTUnwrap(result.commitment)
            XCTAssertEqual(step.stage, .proposed, speaker)
            XCTAssertEqual(step.deadline, "Monday at 11")
            XCTAssertEqual(step.evidence.map(\.end), [2, 4, 6])
            XCTAssertLessThan(result.milestones.last?.level ?? 4, 3)
            let reply = turn(8, speaker == "Lee" ? "Ari" : "Lee", "Yes, that works.")
            let accepted = review(lines + [reply]).commitment
            XCTAssertEqual(accepted?.stage, .accepted)
            XCTAssertEqual(accepted?.deadline, "Monday at 11")
            XCTAssertEqual(accepted?.evidence.map(\.end), [2, 4, 6, 8])
            let sameSide = review(lines + [turn(8, speaker, "Yes, that works.")])
            XCTAssertEqual(sameSide.commitment?.stage, .proposed)
            let interrupted = review(lines + [turn(7, "Guest", "Are you with us?"), reply])
            XCTAssertEqual(interrupted.commitment?.stage, .proposed)
        }
    }

    func testSellerCanWithdrawTheirOwnAcceptedPromise() throws {
        let call = [turn(2, "Lee", "I'll send the pricing by Friday."),
                    turn(4, "Ari", "Please do.")]
        XCTAssertEqual(review(call).commitment?.owner, "Lee")
        let ending = "Actually, I can't send the pricing."
        let retracted = try XCTUnwrap(review(call + [turn(6, "Lee", ending)]).commitment)
        XCTAssertEqual(retracted.stage, .declined)
        XCTAssertEqual(retracted.owner, "")
        XCTAssertEqual(retracted.deadline, "")
        XCTAssertEqual(retracted.evidence.map(\.end), [2, 4, 6])
        let other = review(call + [turn(6, "Chris", ending)])
        XCTAssertEqual(other.commitment?.stage, .accepted)
        XCTAssertEqual(other.commitment?.evidence.map(\.end), [2, 4])
        let unrelated = review(call + [turn(6, "Lee", "I can't send the invoice.")])
        XCTAssertEqual(unrelated.commitment?.stage, .accepted)
    }

    func testBuyerCannotSetTheDeadlineForASellerPromise() {
        let call = [turn(2, "Lee", "I'll send the pricing."), turn(4, "Ari", "Please do."),
                    turn(6, "Lee", "When can you do that?"), turn(8, "Ari", "Friday.")]
        let step = review(call).commitment
        XCTAssertEqual(step?.owner, "Lee")
        XCTAssertEqual(step?.deadline, "")
        XCTAssertEqual(step?.evidence.map(\.end), [2, 4])
    }

    func testSignoffDependenciesCannotProduceFirmActions() {
        for condition in ["once legal signs off", "as long as finance approves",
                          "after board approval", "subject to legal approval"] {
            let text = "I'll sign the contract on Friday, \(condition)."
            let candidate = review([turn(1, "Ari", text)])
            XCTAssertFalse(candidate.milestones.contains { $0.level > 0 }, condition)
            XCTAssertEqual(candidate.commitment?.stage, .conditional, condition)
            XCTAssertEqual(candidate.commitment?.evidence.map(\.end), [1], condition)
            let answer = review([turn(1, "Lee", "Can we meet on Tuesday?"),
                                 turn(3, "Ari", "Yes, \(condition).")])
            XCTAssertEqual(answer.commitment?.stage, .conditional, condition)
        }
    }

    func testPOCCorrectionSurvivesReviewWithoutSavingTheTranscript() throws {
        let call = [turn(1, "Ari", "I'll schedule the POC on Friday."),
                    turn(3, "Ari", "Make that next Monday.")]
        let result = review(call, goal: "Start a pilot")
        XCTAssertEqual(result.status, "Pilot action dated")
        var step = try XCTUnwrap(result.commitment)
        XCTAssertEqual(step.deadline, "next Monday")
        XCTAssertFalse(step.verified)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ReviewStore(directory: directory)
        var row = Review(sourceID: "fixture", title: "POC", goal: "Start a pilot", milestones: result.milestones)
        row.commitment = step
        try store.save(row)
        XCTAssertNil(try store.history().first?.commitment)
        step.verified = true
        row.commitment = step
        try store.save(row)
        let reopened = try XCTUnwrap(ReviewStore(directory: directory).history().first?.commitment)
        XCTAssertEqual(reopened, step)
        XCTAssertEqual(reopened.evidence.compactMap { $0.resolve(in: call) }, call)
        XCTAssertNil(reopened.evidence.last?.resolve(in: [turn(3, "Ari", "Make that Thursday.")]))
        let saved = try String(contentsOf: directory.appendingPathComponent("reviews.json"), encoding: .utf8)
        for line in call { XCTAssertFalse(saved.contains(line.text)) }
    }
}
