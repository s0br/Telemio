import Foundation
import XCTest
@testable import Telemio

final class SalesCoachTests: XCTestCase {
    private func line(_ end: Double, _ speaker: String, _ text: String) -> TranscriptLine {
        TranscriptLine(start: end - 1, end: end, speaker: speaker, text: text)
    }

    private func snapshot(_ lines: [TranscriptLine], at: Double = .infinity, goal: String = "",
                          buyers: Set<String> = ["Pat"]) -> CoachSnapshot {
        MeetingCoach.snapshot(lines: lines, at: at, goal: goal, mySpeaker: "Sam", sellers: ["Tim"], buyers: buyers)
    }

    func testAcceptedMeetingIsLinkedToBothTurnsWithoutFutureLeakage() throws {
        let proposal = line(3, "Sam", "Can we meet Friday at 10?")
        let acceptance = line(5, "Pat", "Yes, that works for us.")
        let call = [acceptance, proposal]
        let before = snapshot(call, at: 4.9)
        XCTAssertEqual(before.commitment?.stage, .proposed)
        XCTAssertFalse(before.hasCounterparty)
        XCTAssertEqual(before.commitment?.evidence.count, 1)
        let result = snapshot(call)
        XCTAssertEqual(result.status, "Owner and date set")
        XCTAssertEqual(result.milestones.map(\.level), [2, 4])
        let step = try XCTUnwrap(result.commitment)
        XCTAssertEqual(step.stage, .accepted)
        XCTAssertEqual(step.action, "Meet")
        XCTAssertEqual(step.owner, "Both sides")
        XCTAssertEqual(step.deadline, "Friday at 10")
        XCTAssertFalse(step.verified)
        XCTAssertEqual(step.evidence.compactMap { $0.resolve(in: call) }, [proposal, acceptance])
        XCTAssertNil(step.evidence.last?.resolve(in: [line(5, "Pat", "No")]))
        XCTAssertNil(step.evidence.last?.resolve(in: [line(5, "Someone else", acceptance.text)]))
    }

    func testUnassignedAndOverlappingTurnsCannotAccept() {
        let seller = line(2, "Sam", "Could you send the proposal by Monday?")
        let yes = line(6, "Pat", "Yes.")
        let other = line(4, "Rae", "I'll send the invite on Friday.")
        XCTAssertTrue(snapshot([other]).milestones.isEmpty)
        XCTAssertFalse(snapshot([other]).hasCounterparty)
        XCTAssertFalse(snapshot([yes], buyers: []).hasCounterparty)
        XCTAssertEqual(snapshot([seller, other, yes]).commitment?.stage, .proposed)
        XCTAssertEqual(snapshot([seller, line(2.2, "Pat", "Yes.")]).commitment?.stage, .proposed)
        XCTAssertEqual(snapshot([seller, line(45, "Pat", "Yes.")]).commitment?.stage, .proposed)
        XCTAssertEqual(snapshot([seller, line(4, "Tim", "Is the line clear?"), yes]).commitment?.stage, .proposed)
        XCTAssertEqual(snapshot([seller, line(4, "Pat", "Yes, I can hear you.")]).commitment?.stage, .proposed)
        let accepted = snapshot([seller, yes])
        XCTAssertEqual(accepted.commitment?.owner, "Pat")
        XCTAssertEqual(accepted.commitment?.deadline, "Monday")
    }

    func testDeclinesAndQualificationsReplacePriorAcceptance() throws {
        let initial = [line(1, "Sam", "Can we meet on Tuesday?"), line(3, "Pat", "Yes")]
        for reply in ["No.", "Actually, let's hold off.", "Tuesday doesn't work."] {
            let result = snapshot(initial + [line(5, "Pat", reply)])
            XCTAssertEqual(result.commitment?.stage, .declined, reply)
            XCTAssertEqual(result.commitment?.deadline, "")
            XCTAssertEqual(result.commitment?.evidence.count, 3)
            XCTAssertEqual(result.milestones.last?.level, 0)
        }
        for reply in ["Yes, if legal approves.", "Only if procurement approves.", "We need security approval first."] {
            let result = snapshot([initial[0], line(2, "Pat", reply)])
            XCTAssertEqual(result.commitment?.stage, .conditional, reply)
            XCTAssertEqual(result.milestones.last?.level, 0)
        }
    }

    func testCounterproposalAndUnrelatedRepliesDoNotCreateOrUndoAnAgreement() {
        let proposal = line(2, "Sam", "Can we meet Friday at 10?")
        let counter = snapshot([proposal, line(4, "Pat", "How about Monday instead?")])
        XCTAssertEqual(counter.commitment?.stage, .proposed)
        XCTAssertEqual(counter.commitment?.deadline, "Monday")
        let call = [proposal, line(4, "Pat", "Friday at 10 works for us.")]
        XCTAssertEqual(snapshot(call).commitment?.stage, .accepted)
        let changedTopic = call + [line(6, "Sam", "Any more questions?"), line(8, "Pat", "No.")]
        XCTAssertEqual(snapshot(changedTopic).commitment?.stage, .accepted)
        let ambiguous = line(2, "Sam", "Can we meet Friday? Can you hear me?")
        XCTAssertNil(snapshot([ambiguous, line(3, "Pat", "Yes.")]).commitment)
    }

    func testPersonalErrandsAndUnrelatedDates() {
        for words in ["I’ll call my dentist tomorrow.", "I will meet my friend Friday.",
                      "I'll send the recipe on Thursday.", "We'll book a holiday on Tuesday."] {
            let result = snapshot([line(5, "Pat", words)])
            XCTAssertNil(result.commitment, words)
            XCTAssertTrue(result.milestones.isEmpty, words)
        }
        let cue = line(3, "Pat", "I'll schedule the pilot when I return from a Monday trip.")
        let result = snapshot([cue], goal: "Start a pilot")
        XCTAssertEqual(result.status, "Pilot date open")
        XCTAssertEqual(result.commitment?.deadline, "")
        XCTAssertEqual(result.commitment?.owner, "Pat")
    }

    func testOwnerMustAnswerDateFollowup() {
        let prompt = [line(1, "Pat", "I'll send the quote."), line(3, "Sam", "When can you do that?")]
        let reply = snapshot(prompt + [line(5, "Pat", "Friday at 10.")])
        XCTAssertEqual(reply.commitment?.deadline, "Friday at 10")
        XCTAssertEqual(reply.commitment?.evidence.count, 3)
        XCTAssertEqual(reply.milestones.last?.level, 4)
        let other = snapshot(prompt + [line(5, "Alex", "Friday.")], buyers: ["Pat", "Alex"])
        XCTAssertEqual(other.commitment?.deadline, "")
        let unrelated = snapshot([prompt[0], line(3, "Sam", "When is your dentist appointment?"), line(5, "Pat", "Friday.")])
        XCTAssertEqual(unrelated.commitment?.deadline, "")
    }

    func testPilotKeepsItsOwnRequestAndAcceptanceAnchors() {
        let pilot = line(1, "Pat", "Can we run a pilot?")
        let request = snapshot([pilot], goal: "Start a pilot")
        XCTAssertEqual(request.commitment?.stage, .proposed)
        XCTAssertEqual(request.commitment?.owner, "")
        XCTAssertEqual(request.commitment?.evidence.first?.resolve(in: [pilot]), pilot)
        let lines = [pilot, line(3, "Sam", "Can we schedule the pilot on Friday?"),
                     line(5, "Pat", "Sounds good."), line(7, "Pat", "I will send the quote on Monday.")]
        let scheduled = snapshot(lines, goal: "Start a pilot")
        XCTAssertEqual(scheduled.status, "Pilot action dated")
        XCTAssertEqual(scheduled.commitment?.stage, .accepted)
        XCTAssertEqual(scheduled.commitment?.deadline, "Friday")
        XCTAssertEqual(scheduled.commitment?.evidence.map(\.end), [3, 5])
        XCTAssertEqual(snapshot(lines).commitment?.deadline, "Monday")
        XCTAssertEqual(snapshot(lines, goal: "Get a quote").status, "Action dated")
    }

    func testSaveRequiresVerificationAndResolvesEvidenceWithoutStoringQuotes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ReviewStore(directory: folder)
        let lines = [line(1, "Sam", "Can we meet on Monday?"), line(2, "Pat", "Sounds good.")]
        let goal = snapshot(lines)
        var review = Review(sourceID: "clip", title: "Clip", goal: "Next step", milestones: goal.milestones)
        review.commitment = goal.commitment
        try store.save(review)
        let first = try XCTUnwrap(store.history().first)
        XCTAssertNil(first.commitment)
        review.commitment?.verified = true
        review.commitment?.deadline = "Tuesday"
        review.salesOutcome = .followUp
        try store.save(review)
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.firstSavedAt, first.firstSavedAt)
        XCTAssertEqual(saved.commitment?.stage, .accepted)
        XCTAssertEqual(saved.commitment?.deadline, "Tuesday")
        XCTAssertEqual(saved.salesOutcome, .followUp)
        XCTAssertEqual(saved.commitment?.evidence.compactMap { $0.resolve(in: lines) }, lines)
        let json = try String(contentsOf: folder.appendingPathComponent("reviews.json"), encoding: .utf8)
        for line in lines { XCTAssertFalse(json.contains(line.text)) }
        try store.delete(id: saved.id)
        XCTAssertTrue(try store.history().isEmpty)
    }

    func testOutcomeGroupsDeduplicateAndUseAnIndependentLaterCohort() {
        let budget = Milestone(time: 1, label: "Buyer stated a budget", evidence: "", level: 2)
        let decision = Milestone(time: 2, label: "Buyer decision", evidence: "", level: 3)
        func review(_ index: Int) -> Review {
            let won = index.isMultiple(of: 2)
            let date = Date(timeIntervalSince1970: Double(index))
            var row = Review(sourceID: "file:v2:" + SourceIdentity.digest("clip-\(index)"), title: "Clip", updatedAt: date,
                             milestones: won ? [budget, decision] : [decision, budget])
            row.salesOutcome = won ? .won : .lost
            return row
        }
        let rows = (0..<18).map(review)
        let duplicate = MeetingCoach.learning(reviews: Array(repeating: rows[0], count: 20))
        XCTAssertTrue(duplicate.contains("Won 1 "))
        XCTAssertTrue(duplicate.contains("at least 3"))
        let comparison = MeetingCoach.learning(reviews: rows.reversed() + rows)
        XCTAssertTrue(comparison.contains("Earlier\nBudget  6/6 won · 0/6 lost"))
        XCTAssertTrue(comparison.contains("Latest third\nBudget  3/3 won · 0/3 lost"))
        XCTAssertTrue(comparison.contains("Pilot request  0/3 won · 0/3 lost"))
    }
}
