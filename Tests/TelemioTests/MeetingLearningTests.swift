import XCTest
@testable import Telemio

final class MeetingLearningTests: XCTestCase {
    private func marker(_ time: Double, _ label: String, level: Int = 0) -> Milestone {
        let line = TranscriptLine(start: time - 1, end: time, speaker: "Alex", text: "Private words")
        return Milestone(time: time, label: label, evidence: "", level: level, turn: SalesAnchor(line))
    }

    private func review(_ id: String, _ cues: [Milestone], won: Bool = true) -> Review {
        var row = Review(sourceID: "file:v2:" + SourceIdentity.digest(id), title: id, goal: "Pilot",
                         updatedAt: Date(timeIntervalSince1970: 200), milestones: cues)
        row.salesOutcome = won ? .won : .lost
        row.goalFeedback = cues.compactMap { item in
            GoalCorrection.Key(item).map { GoalCorrection(key: $0, choice: .confirmed) }
        }
        return row
    }

    private let objection = "Budget objection"
    private let offer = "Seller proposed a step"

    func testCountsMeetingsAndAnchorsTheFirstConfirmedPreDecisionCue() {
        let buyer = marker(4, objection)
        let seller = marker(6, offer, level: 2)
        let decision = marker(12, "Buyer decision", level: 3)
        let first = review("First", [seller, buyer, decision, marker(9, objection)])
        let second = review("Second", [marker(3, "Buyer raised a concern")], won: false)
        let late = review("Late", [marker(15, objection), decision])
        let tied = review("Tied", [marker(12, objection), decision])
        let report = MeetingLearning([first, second, late, tied], topic: .objection)
        XCTAssertEqual(report.examples.count, 2)
        let candidates = report.count { $0.response != nil }
        XCTAssertEqual(candidates.wins, 1)
        XCTAssertEqual(candidates.losses, 0)
        XCTAssertEqual(report.examples.first { $0.row.id == first.id }?.cue.turn, buyer.turn)
        XCTAssertEqual(report.examples.first { $0.row.id == first.id }?.response?.turn, seller.turn)
        XCTAssertEqual(MeetingLearning([first, second], topic: .budget).examples.count, 1)
        XCTAssertEqual(MeetingLearning([first, second], topic: .concern).examples.count, 1)
    }

    func testRejectsUnconfirmedStaleDuplicateOrExcludedAndAppliesCorrection() throws {
        let original = marker(2, objection)
        let key = try XCTUnwrap(GoalCorrection.Key(original))
        var row = review("A", [original])
        row.goalFeedback = nil
        let unreviewed = MeetingLearning([row], topic: .objection)
        XCTAssertTrue(unreviewed.examples.isEmpty)
        XCTAssertEqual(unreviewed.unreviewed, 1)
        row.goalFeedback = [.init(key: key, choice: .irrelevant)]
        XCTAssertTrue(MeetingLearning([row], topic: .objection).examples.isEmpty)
        row.goalFeedback = [.init(key: key, choice: .unresolved)]
        XCTAssertEqual(MeetingLearning([row], topic: .objection).conflicts, 1)
        let changed = marker(3, "Buyer stated a need", level: 1)
        row.milestones = [changed]
        row.goalFeedback = [.init(key: key, choice: .confirmed)]
        XCTAssertTrue(MeetingLearning([row], topic: .need).examples.isEmpty)
        let newKey = try XCTUnwrap(GoalCorrection.Key(changed))
        row.goalFeedback = [.init(key: newKey, choice: .interest)]
        XCTAssertTrue(MeetingLearning([row], topic: .need).examples.isEmpty)
        let corrected = MeetingLearning([row], topic: .interest)
        XCTAssertEqual(corrected.examples.first?.cue.label, "Buyer expressed interest")
        XCTAssertEqual(corrected.examples.first?.corrections, 1)
        XCTAssertEqual(row.milestones, [changed])
        row.milestones = [changed, changed]
        XCTAssertTrue(MeetingLearning([row], topic: .interest).examples.isEmpty)
    }

    func testDoesNotBridgeInterveningTurnsOverlapsOrUnreviewedProposals() {
        let buyer = marker(4, objection)
        let later = marker(7, offer, level: 2)
        let cases = [
            [buyer, marker(65, offer, level: 2)],
            [buyer, marker(4.5, offer, level: 2)],
            [buyer, marker(6, offer, level: 1)],
            [buyer, marker(3.5, "Buyer stated a need"), later],
            [buyer, marker(7.5, "Buyer stated a need"), later],
            [buyer, marker(6, "Buyer raised a concern"), later],
            [buyer, marker(6, "Buyer decision", level: 3), later],
            [buyer, marker(7, "Pricing question", level: 2), later]
        ]
        for cues in cases {
            let sample = MeetingLearning([review("A", cues)], topic: .objection)
            XCTAssertEqual(sample.examples.count, 1)
            XCTAssertNil(sample.examples.first?.response)
        }
        var noApproval = review("A", [buyer, later])
        noApproval.goalFeedback?.removeLast()
        XCTAssertNil(MeetingLearning([noApproval], topic: .objection).examples.first?.response)
    }

    func testCorrectedCueCanLinkUniqueNextProposalAtSixtySeconds() throws {
        let cue = marker(5, "Buyer stated a need", level: 1)
        let proposal = marker(65, offer, level: 2)
        let laterTie = [marker(72, "Pricing question", level: 2), marker(72, "Pilot requested", level: 2)]
        var row = review("Corrected", laterTie + [proposal, cue])
        let key = try XCTUnwrap(GoalCorrection.Key(cue))
        row.goalFeedback?.append(.init(key: key, choice: .interest))
        let sample = MeetingLearning([row], topic: .interest)
        XCTAssertEqual(sample.examples.first?.response, proposal)
        XCTAssertEqual(sample.examples.first?.cue.turn, cue.turn)
    }

    func testDeduplicatesBeforeFilteringAndRejectsDisputedCopies() {
        let cue = marker(3, objection)
        let original = review("Same", [cue])
        var newer = original
        newer.sourceID = "meetings:v2:" + SourceIdentity.digest("service") + ":meeting:" + SourceIdentity.digest("Same")
        newer.goal = "Budget"
        newer.updatedAt = original.updatedAt.addingTimeInterval(1)
        newer.salesOutcome = .lost
        let sample = MeetingLearning([original, newer], topic: .objection)
        XCTAssertEqual(sample.duplicates, 1)
        XCTAssertEqual(sample.examples.map { $0.row.id }, [newer.id])
        XCTAssertTrue(MeetingLearning([original, newer], topic: .objection, goal: original.goal).examples.isEmpty)
        newer.updatedAt = original.updatedAt
        let disputed = MeetingLearning([newer, original], topic: .objection)
        XCTAssertEqual(disputed.disputed, 1)
        XCTAssertTrue(disputed.examples.isEmpty)
        var old = original
        old.sourceID = "unlinked"
        XCTAssertEqual(MeetingLearning([old], topic: .objection).unlinked, 1)
        var untitled = original
        untitled.salesOutcome = .unknown
        XCTAssertTrue(MeetingLearning([untitled], topic: .objection).examples.isEmpty)
    }

    func testFeedbackRetainsExplicitMixedAndOpenCallRatingsOncePerCategory() throws {
        let cue = marker(4, objection)
        let helpful = CoachFeedback(kind: .pricing, time: 4, helpful: true, anchor: cue.turn)
        let unhelpful = CoachFeedback(kind: .pricing, time: 7, helpful: false, anchor: nil)
        var a = review("A", [cue])
        a.salesOutcome = .unknown
        a.coachingFeedback = [helpful, .init(kind: .pricing, time: 6, helpful: true, anchor: nil)]
        var b = review("B", [])
        b.coachingFeedback = [unhelpful]
        b.goal = "Schedule demo"
        var c = review("C", [cue])
        c.coachingFeedback = [unhelpful, helpful, .init(kind: .blocker, time: 10, helpful: false, anchor: nil)]
        var stale = review("D", [cue])
        stale.coachingFeedback = [.init(kind: .pricing, time: 7, helpful: true, anchor: cue.turn),
                                  .init(kind: .pricing, time: .infinity, helpful: true, anchor: nil)]
        let rows = [a, a, b, c, stale]
        let report = MeetingLearning(rows, topic: .objection)
        XCTAssertEqual(report.feedback.map(\.kind), [.pricing, .blocker])
        let group = try XCTUnwrap(report.feedback.first)
        XCTAssertEqual(group.helpful, 1)
        XCTAssertEqual(group.unhelpful, 1)
        XCTAssertEqual(group.mixed, 1)
        XCTAssertEqual(group.samples.count, 3)
        XCTAssertEqual(group.samples.first(where: { $0.id == c.id })?.ratings, [helpful, unhelpful])
        XCTAssertEqual(report.feedback.last?.unhelpful, 1)
        let filtered = MeetingLearning(rows, topic: .budget, goal: "Pilot")
        XCTAssertEqual(filtered.feedback.first?.unhelpful, 0)
        XCTAssertEqual(filtered.feedback.first?.samples.count, 2)
    }

    func testCountsActionCorrectionsAndExcludesInvalidMarkerTimes() {
        let cue = marker(4, objection)
        var row = review("Valid", [cue])
        row.feedback = [.init(kind: .corrected, at: row.updatedAt), .init(kind: .confirmed, at: row.updatedAt)]
        let broken = review("Broken", [cue, marker(.nan, offer, level: 2)])
        let sample = MeetingLearning([broken, row], topic: .objection)
        XCTAssertEqual(sample.examples.map(\.id), [row.id])
        XCTAssertEqual(sample.examples.first?.corrections, 1)
    }
}
