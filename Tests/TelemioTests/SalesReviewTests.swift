import Foundation
import XCTest
@testable import Telemio

final class SalesReviewTests: XCTestCase {
    @MainActor
    func testNoteAndHistoryEditsNeverConfirmAChangedTranscript() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let turn = TranscriptLine(start: 1, end: 2, speaker: "Sam", text: "Send a quote")
        let step = SalesCommitment(action: "Quote", evidence: [SalesAnchor(turn)], verified: true)
        let saved = Review(sourceID: "call", title: "Call", commitment: step,
                           transcriptDigest: SourceIdentity.transcript([turn]), additionalActions: [step])
        try store.save(saved)
        let s = Session(store: store)
        defer { s.shutdown(); try? FileManager.default.removeItem(at: dir) }
        s.load(Recording(title: "Call", url: dir.appendingPathComponent("clip.mov"),
                         transcript: [turn], sourceID: saved.id))
        s.goalsEnabled = false
        s.lines = [turn, TranscriptLine(start: 2, end: 3, speaker: "Sam", text: "Wait")]
        s.note = "Notes only"
        s.save()
        s.goalsEnabled = true
        XCTAssertTrue(s.decisionNeedsReview)
        XCTAssertTrue(s.additionalNeedsReview)
        XCTAssertFalse(s.canShowSavedEvidence)
        var edit = try XCTUnwrap(store.history().first)
        XCTAssertEqual(edit.notes, "Notes only")
        XCTAssertEqual(edit.transcriptDigest, saved.transcriptDigest)
        XCTAssertEqual(edit.steps, saved.steps)
        edit.notes = "Archive edit"
        s.persist(edit)
        XCTAssertTrue(s.decisionNeedsReview)
        XCTAssertTrue(s.additionalNeedsReview)
        XCTAssertFalse(s.canShowSavedEvidence)
        XCTAssertEqual(try store.history().first?.transcriptDigest, saved.transcriptDigest)
    }

    func testBlankConfirmedActionsAreNotArchived() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ReviewStore(directory: dir)
        let blank = SalesCommitment(action: " \n\t", verified: true)
        try store.save(Review(sourceID: "call", title: "Call", commitment: blank, additionalActions: [blank]))
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertTrue(saved.steps.isEmpty)
        XCTAssertNil(saved.feedback)
        XCTAssertTrue(saved.readyToSave)
    }

    @MainActor
    func testUnassignedAndPartialRemappingKeepStoredMilestones() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let saved = Milestone(time: 3, label: "Pilot requested", evidence: "", level: 2)
        try store.save(Review(sourceID: "call", title: "Meeting", milestones: [saved]))
        let s = Session(store: store)
        defer { s.shutdown(); try? FileManager.default.removeItem(at: dir) }
        let row = TranscriptLine(start: 0, end: 3, speaker: "", text: "Hello")
        s.load(Recording(title: "Meeting", url: dir.appendingPathComponent("clip.mov"),
                         transcript: [row], sourceID: "call"))
        s.duration = 4
        s.applySpeakerLabels([.init(start: 0, end: 3, speaker: "Pat", text: row.text)])
        s.note = "Check these timestamps"
        s.save()
        XCTAssertEqual(try store.history().first?.milestones, [saved])
        s.me = "Sam"
        s.save()
        XCTAssertEqual(try store.history().first?.milestones, [saved])
        s.buyers = ["Pat"]
        s.save()
        XCTAssertEqual(try store.history().first?.milestones, [])
    }

    @MainActor
    func testUnverifiedEditsSurviveSeekingToCheckAnAnchor() async {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        let row = TranscriptLine(start: 1, end: 4, speaker: "Pat", text: "I'll send the proposal by Monday.")
        s.load(Recording(title: "Meeting", url: URL(fileURLWithPath: "/fixture.mov"), transcript: [row]))
        s.duration = 10
        s.me = "Sam"
        s.buyers = ["Pat"]
        s.choose(.notebook)
        XCTAssertEqual(s.decision.deadline, "Monday")
        s.decision.owner = "Corrected owner"
        s.decision.deadline = "Tuesday"
        s.dismiss()
        s.seek(row.start)
        s.choose(.notebook)
        XCTAssertEqual(s.decision.owner, "Corrected owner")
        XCTAssertEqual(s.decision.deadline, "Tuesday")
        XCTAssertEqual(s.decision.evidence, [SalesAnchor(row)])
        XCTAssertFalse(s.decision.verified)
        s.closeSource()
        XCTAssertEqual(s.decision, SalesCommitment())
    }

    @MainActor
    func testLiveReversalRequiresExplicitChoiceAndPreservesOutcome() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let s = Session(store: store)
        defer { s.shutdown(); try? FileManager.default.removeItem(at: dir) }
        s.beginLiveReview(title: "Meeting")
        func say(_ text: String, at end: Double, buyer: Bool) {
            let line = TranscriptLine(start: end - 1, end: end, speaker: "", text: text)
            s.appendLiveTranscript([line])
            s.reviewLine(line)
            s.isBuyer = buyer
            s.logQuote()
        }
        say("Can we meet Friday at 10?", at: 2, buyer: false)
        say("Yes, that works for us.", at: 4, buyer: true)
        s.choose(.notebook)
        s.decision.verified = true
        s.salesOutcome = .proposal
        s.save()
        XCTAssertEqual(try store.history().first?.commitment?.stage, .accepted)
        say("Actually, let's hold off.", at: 6, buyer: true)
        s.choose(.notebook)
        XCTAssertTrue(s.decisionNeedsReview)
        s.note = "New note"
        s.save()
        XCTAssertEqual(try store.history().first?.notes, "")
        s.keepDecision()
        XCTAssertFalse(s.decisionNeedsReview)
        s.save()
        XCTAssertEqual(try store.history().first?.commitment?.stage, .accepted)
        s.useSuggestion(try XCTUnwrap(s.coach.commitment))
        s.decision.verified = true
        s.save()
        XCTAssertEqual(try store.history().first?.commitment?.stage, .declined)
        s.removeSavedDecision = true
        XCTAssertNotNil(try store.history().first?.commitment)
        s.save()
        let review = try XCTUnwrap(store.history().first)
        XCTAssertNil(review.commitment)
        XCTAssertEqual(review.salesOutcome, .proposal)
        XCTAssertEqual(review.notes, "New note")
    }
}
