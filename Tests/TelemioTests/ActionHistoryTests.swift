import XCTest
@testable import Telemio

final class ActionHistoryTests: XCTestCase {
    private func line(_ end: Double, _ who: String, _ text: String) -> TranscriptLine {
        .init(start: end - 1, end: end, speaker: who, text: text)
    }
    private func snapshot(_ lines: [TranscriptLine], at time: Double = .infinity,
                          goal: String = "Agree a next step", criterion: GoalCriterion? = nil) -> CoachSnapshot {
        MeetingCoach.snapshot(lines: lines, at: time, goal: goal, mySpeaker: "Lee",
                              buyers: ["Ari", "Mo"], criterion: criterion)
    }

    func testEveryTurnAndReverseSeekPreserveIndependentOwnersAndDeadlines() throws {
        let lines = [line(1, "Lee", "Could you send the proposal by Monday?"),
                     line(2, "Ari", "Yes, I can."),
                     line(3, "Mo", "I'll schedule the pilot on Friday."),
                     line(4, "Guest", "I'll send the contract by Sunday."),
                     line(5, "Mo", "I can't send the proposal."),
                     line(6, "Ari", "I can't send the proposal."),
                     line(7, "Mo", "I'll call my dentist tomorrow.")]
        let expected: [[SalesStage]] = [[], [.proposed], [.accepted], [.accepted, .accepted],
            [.accepted, .accepted], [.accepted, .accepted], [.declined, .accepted], [.declined, .accepted]]
        for i in Array(expected.indices) + Array(expected.indices.reversed()) {
            let result = snapshot(lines, at: Double(i))
            XCTAssertEqual(result.actions.map(\.stage), expected[i], "Through turn \(i)")
            XCTAssertEqual(result.actions, snapshot(Array(lines.prefix(i))).actions)
            for action in result.actions {
                XCTAssertTrue(action.evidence.allSatisfy { $0.end <= Double(i) })
                XCTAssertTrue(action.history?.allSatisfy { $0.turn.end <= Double(i) } == true)
                XCTAssertFalse(action.verified)
            }
        }
        let steps = snapshot(lines).actions
        XCTAssertEqual(steps.first?.history?.map(\.kind), [.proposal, .acceptance, .withdrawal])
        XCTAssertEqual(steps.first?.evidence.map(\.end), [1, 2, 6])
        XCTAssertEqual(steps.first?.owner, "")
        XCTAssertEqual(steps.last?.owner, "Mo")
        XCTAssertEqual(steps.last?.deadline, "Friday")
        XCTAssertEqual(snapshot(lines, goal: "Start a pilot").commitment, steps.last)
    }

    func testJointCounterofferAndSellerRetractionKeepTheirOwnTurns() {
        let lines = [line(1, "Lee", "Can we meet on Friday?"),
                     line(2, "Ari", "How about Monday instead?"),
                     line(3, "Lee", "That works."),
                     line(4, "Lee", "I'll send the pricing on Tuesday."),
                     line(5, "Mo", "Please do."),
                     line(6, "Ari", "I'll review the quote on Thursday."),
                     line(7, "Lee", "I can't send the pricing.")]
        let steps = snapshot(lines).actions
        XCTAssertEqual(steps.map(\.stage), [.accepted, .declined, .accepted])
        XCTAssertEqual(steps.first?.history?.map(\.kind), [.proposal, .counteroffer, .acceptance])
        XCTAssertEqual(steps.first?.deadline, "Monday")
        XCTAssertEqual(steps.dropFirst().first?.history?.map(\.kind), [.proposal, .acceptance, .withdrawal])
        XCTAssertEqual(steps.last?.evidence.map(\.end), [6])
    }

    func testConflictingRepliesFlagReviewWithoutRevokingAnotherBuyersPromise() {
        let start = [line(1, "Lee", "Could you send the quote on Friday?")]
        let accepted = start + [line(2, "Ari", "Yes."), line(3, "Mo", "No.")]
        let conflict = snapshot(accepted)
        XCTAssertEqual(conflict.actions.first?.owner, "Ari")
        XCTAssertEqual(conflict.actions.first?.evidence.map(\.end), [1, 2])
        XCTAssertFalse(conflict.flags.isEmpty)
        XCTAssertEqual(snapshot(start + [line(2, "Ari", "No.")]).actions.first?.history?.last?.kind, .decline)
        XCTAssertEqual(snapshot(start + [line(2, "Ari", "Only if legal approves.")]).actions.first?.history?.last?.kind,
                       .qualification)
    }

    func testCriteriaAreBoundToRoleWholePhraseTimeAndAction() {
        let lines = [line(1, "Lee", "Could you review the NDA on Monday?"),
                     line(2, "Guest", "I'll review the NDA on Monday."),
                     line(3, "Mo", "Is that an NDA?"),
                     line(4, "Ari", "I'll review the NDA by Friday."),
                     line(5, "Ari", "The agenda is ready.")]
        let rule = GoalCriterion(phrase: "nda")
        let goal = "Security handoff"
        XCTAssertEqual(snapshot(lines, at: 3.9, goal: goal, criterion: rule).criterionEvidence.map(\.end), [3])
        let end = snapshot(lines, goal: goal, criterion: rule)
        XCTAssertEqual(end.criterionEvidence.map(\.end), [3, 4])
        XCTAssertEqual(end.commitment?.owner, "Ari")
        XCTAssertEqual(snapshot(lines, goal: goal, criterion: .init(phrase: "NDA", needsAction: true))
            .criterionEvidence.map(\.end), [4])
        XCTAssertEqual(snapshot(lines, goal: goal, criterion: .init(phrase: "NDA", side: .seller))
            .criterionEvidence.map(\.end), [1])
        XCTAssertTrue(snapshot(lines, goal: goal, criterion: .init(phrase: ".*")).criterionEvidence.isEmpty)
        XCTAssertEqual(GoalRule.allCases.map(\.rawValue), MeetingCoach.goals)
    }

    @MainActor
    func testSaveReopenIndependentCorrectionsOnlyAfterConfirmation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ReviewStore(directory: dir)
        let rows = [line(1, "Ari", "I'll send the proposal by Monday."), line(2, "Mo", "I'll review the NDA on Friday.")]
        let clip = Recording(title: "Example", url: dir.appendingPathComponent("test.mov"), transcript: rows, sourceID: "example")
        let s = Session(store: store)
        defer { s.shutdown() }
        s.load(clip)
        s.duration = 3
        s.me = "Lee"
        s.buyers = ["Ari", "Mo"]
        s.goal = "Security handoff"
        s.criterion = GoalCriterion(phrase: "NDA")
        s.choose(.notebook)
        XCTAssertEqual(s.decision.owner, "Mo")
        s.decision.verified = true
        s.addDecision(try XCTUnwrap(s.endCoach.actions.first))
        s.save()
        XCTAssertTrue(try store.history().isEmpty)
        let draft = try XCTUnwrap(s.additionalDecisions.first)
        var item = draft.item
        item.owner = "Ari and counsel"
        item.calendarDeadline = .init(instant: Date(timeIntervalSince1970: 1_800_000_000),
                                      timeZoneID: "America/Chicago", ambiguous: false)
        item.verified = true
        s.editDecision(draft.id, item: item)
        s.save()
        let row = try XCTUnwrap(store.history().first)
        XCTAssertEqual(row.additionalActions, [item])
        XCTAssertEqual(row.commitment?.owner, "Mo")
        XCTAssertEqual(row.criterion, s.criterion)
        let reopened = Session(store: ReviewStore(directory: dir))
        defer { reopened.shutdown() }
        reopened.load(clip)
        XCTAssertEqual(reopened.additionalDecisions.first?.item, item)
        XCTAssertFalse(reopened.additionalNeedsReview)
        reopened.setCaption(at: 0, speaker: "Ari", text: "I cannot send it.")
        XCTAssertTrue(reopened.additionalNeedsReview)
        let data = try String(contentsOf: dir.appendingPathComponent("reviews.json"), encoding: .utf8)
        for line in rows { XCTAssertFalse(data.contains(line.text)) }
        var unsafe = row
        unsafe.additionalActions?.append(SalesCommitment(action: "Unverified"))
        try store.save(unsafe)
        XCTAssertEqual(try store.history().first?.additionalActions, [item])
    }

    func testLiteralClockCorrectionRequiresTheSameOwnerAndAnExistingTime() {
        let initial = line(1, "Ari", "I'll send the proposal on Tuesday at 9 am.")
        let changed = snapshot([initial, line(2, "Ari", "Actually, make that 11:30 instead.")])
        XCTAssertEqual(changed.actions.count, 1)
        XCTAssertEqual(changed.commitment?.deadline, "Tuesday at 11:30")
        XCTAssertEqual(changed.commitment?.history?.map(\.kind), [.acceptance, .correction])
        XCTAssertNil(changed.commitment?.calendarDeadline)
        let otherBuyer = snapshot([initial, line(2, "Mo", "Make that 11.")])
        XCTAssertEqual(otherBuyer.commitment?.deadline, "Tuesday at 9 am")
        let missing = snapshot([line(1, "Ari", "I'll send the proposal."), line(2, "Ari", "Make that 11.")])
        XCTAssertEqual(missing.commitment?.deadline, "")
    }

    func testAmbiguousCalendarDatesDoNotInventAnInstant() {
        let d = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(SalesCalendarDeadline(instant: d, timeZoneID: "America/Chicago", ambiguous: true).instant)
        XCTAssertNil(SalesCalendarDeadline(instant: d, timeZoneID: "Bad/Location", ambiguous: false).instant)
        XCTAssertEqual(SalesCalendarDeadline(instant: d, timeZoneID: "America/Chicago", ambiguous: false).instant, d)
        let commitment = snapshot([line(1, "Ari", "I'll send the proposal tomorrow.")]).commitment
        XCTAssertEqual(commitment?.deadline, "tomorrow")
        XCTAssertNil(commitment?.calendarDeadline)
    }
}
