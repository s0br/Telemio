#if DEBUG
import XCTest
@testable import Telemio

final class ReviewIntegrationTests: XCTestCase {
    func testSpokenHourNeedsExplicitAcceptanceAndPreservesTheOriginalWords() {
        let turns = [
            TranscriptLine(start: 0.1, end: 1, speaker: "Bob", text: "I'm interested in setup."),
            TranscriptLine(start: 2, end: 3, speaker: "Ada", text: "Can we meet Friday at ten?"),
            TranscriptLine(start: 4, end: 5, speaker: "Bob", text: "Yes, that works for us.")
        ]
        func snapshot(_ t: Double) -> CoachSnapshot {
            MeetingCoach.snapshot(lines: turns, at: t, goal: "Agree a next step",
                                  mySpeaker: "Ada", buyers: ["Bob"])
        }
        XCTAssertNotEqual(snapshot(1.5).commitment?.stage, .accepted)
        XCTAssertNotEqual(snapshot(4.9).commitment?.stage, .accepted)
        XCTAssertEqual(snapshot(5).commitment?.stage, .accepted)
        XCTAssertEqual(snapshot(5).commitment?.deadline, "Friday at ten")
        XCTAssertEqual(snapshot(5).commitment?.evidence.count, 2)
        XCTAssertNil(SalesAction.parse("Can we meet Friday at two sites?"))
    }

    @MainActor
    func testBuyerLanguageNeverChangesCommitmentAndCorrectionExpiresOnRelink() async throws {
        let host = try WorkflowJourney()
        defer { host.clean() }
        try host.fixtures()
        let text = "I'm interested in a pilot."
        let turns = [
            TranscriptLine(start: 0.1, end: 0.9, speaker: "Ada", text: "Can we meet Friday at 10?"),
            TranscriptLine(start: 1.1, end: 1.8, speaker: "Bob", text: "Yes, that works for us."),
            TranscriptLine(start: 2.2, end: 2.9, speaker: "Bob", text: text),
            TranscriptLine(start: 3.1, end: 4.2, speaker: "Ada", text: "I'll send the invite on Thursday.")
        ]
        try TranscriptParser.export(turns).write(to: host.captions, options: .atomic)
        try await host.loadFixture()
        let s = host.session
        s.assign("Ada", to: .selfSpeaker)
        s.assign("Bob", to: .buyer)
        s.seek(3)
        try await host.wait("goal and reaction") { !s.seekPending && s.coach.hasCounterparty && !s.reactionEvents.isEmpty }
        await s.settleTake()
        let actions = s.coach.actions, markers = s.coach.milestones
        XCTAssertFalse(markers.isEmpty)
        let event = try XCTUnwrap(s.reactionEvents.first { $0.label == .interested })
        XCTAssertTrue(s.searchReactions.isEmpty)
        s.reviewReaction(event, decision: .accepted, label: .curious)
        XCTAssertEqual(s.searchReactions.map { $0.event.label }, [.curious])
        XCTAssertEqual(s.coach.actions, actions)
        XCTAssertEqual(s.coach.milestones, markers)
        let revision = s.transcriptRevision, scope = s.speakerLinkScope
        let suggestion = AssistantWording(id: "L3", line: turns[2], label: .interested, topic: "pilot", quote: text)
        s.choose(.assistant)
        s.dismiss()
        s.seek(0.6)
        try await host.wait("back") { !s.seekPending }
        XCTAssertTrue(s.reactionEvents.isEmpty)
        XCTAssertFalse(s.acceptAssistantWording(suggestion, revision: revision))
        XCTAssertEqual(s.reactions(for: nil, through: s.duration).map(\.label), [.curious])
        s.setCaption(at: 2, speaker: "Ada", text: "Different turn.")
        XCTAssertNotEqual(revision, s.transcriptRevision)
        XCTAssertNotEqual(scope, s.speakerLinkScope)
        XCTAssertTrue(s.searchReactions.isEmpty)
        s.closeSource()
        s.load(Recording.local(host.movie))
        try await host.wait("unlabelled") { s.duration > 0 && s.recordingMetrics.finished }
        XCTAssertTrue(s.reactionEvents.isEmpty && s.lines.isEmpty && s.speakerLinks.isEmpty)
        XCTAssertFalse(s.acceptAssistantWording(suggestion, revision: revision))
        XCTAssertFalse(s.voice.points.isEmpty)
    }

    @MainActor
    func testLiveHostHasExpiryAndNoHistoryAfterStop() async throws {
        let host = try WorkflowJourney()
        defer { host.clean() }
        let s = host.session
        s.beginLiveReview(title: "QA")
        s.appendLiveTranscript([.init(start: 0, end: 1, speaker: "Bob", text: "I'm curious about setup.")])
        XCTAssertEqual(s.lines.first?.speaker, "")
        s.annotateReaction(.bored, topic: "setup", track: nil)
        XCTAssertTrue(s.reactionEvents.contains { $0.label == .bored })
        s.appendLiveTranscript([.init(start: 34, end: 35, speaker: "", text: "Thank you.")])
        XCTAssertTrue(s.reactions(for: nil, through: 1).isEmpty)
        XCTAssertTrue(s.searchReactions.isEmpty)
        s.annotateReaction(.curious, topic: "setup", track: nil)
        XCTAssertFalse(s.searchReactions.isEmpty)
        s.stopLive()
        XCTAssertFalse(s.canUndoReaction)
        XCTAssertTrue(s.searchReactions.isEmpty && s.speakerLinks.isEmpty)
        s.annotateReaction(.interested, topic: "setup", track: nil)
        XCTAssertTrue(s.searchReactions.isEmpty)
        XCTAssertTrue(try host.store.history().isEmpty)
    }
}
#endif
