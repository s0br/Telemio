#if DEBUG
import XCTest
@testable import Telemio

final class ReactionJourneyTests: XCTestCase {
    @MainActor
    func testRecordedReactionLoopEditReopenDelete() async throws {
        let host = try WorkflowJourney()
        defer { host.clean() }
        try host.fixtures()
        let lines = [
            TranscriptLine(start:0.1,end:0.8,speaker:"Pat",text:"Setup has been frustrating, but I’m interested in a pilot."),
            TranscriptLine(start:1.1,end:1.8,speaker:"Pat",text:"I’m not frustrated with setup anymore."),
            TranscriptLine(start:2.1,end:2.8,speaker:"Alex",text:"I’m bored with this demo."),
            TranscriptLine(start:3.1,end:3.8,speaker:"Pat",text:"Alex said the demo was boring.")
        ]
        try TranscriptParser.export(lines).write(to: host.captions, options:.atomic)
        try await host.loadFixture()
        let s = host.session
        s.goalsEnabled = false
        s.pause()
        s.seek(0.6)
        try await host.wait("before") { !s.seekPending }
        XCTAssertTrue(s.reactionEvents.isEmpty)
        s.seek(1.0)
        try await host.wait("two topics") { !s.seekPending }
        XCTAssertEqual(s.reactionEvents.map(\.label),[.frustrated,.interested])
        let event = try XCTUnwrap(s.reactionEvents.first)
        s.reviewReaction(event,decision:.dismissed)
        XCTAssertEqual(s.reactionEvents.count,1)
        s.undoReaction()
        s.reviewReaction(event,decision:.accepted,label:.annoyed)
        s.annotateReaction(.curious, topic:"setup", track:nil)
        s.save()
        let saved = try XCTUnwrap(host.store.history().first,s.message)
        XCTAssertNotNil(saved.participantGeneration)
        XCTAssertNil(saved.commitment)
        XCTAssertTrue(saved.milestones.isEmpty)
        s.closeSource()
        XCTAssertTrue(s.reactionEvents.isEmpty)
        let review = Session(store: host.store)
        defer { review.shutdown() }
        review.choose(.history)
        review.reopen(saved,file:host.movie,captions:host.captions)
        try await host.wait("open again") { review.duration > 0 && !review.seekPending && !review.busy }
        review.seek(1)
        try await host.wait("restored") { !review.seekPending }
        XCTAssertEqual(Set(review.reactionEvents.map(\.label)), [.annoyed,.curious,.interested], review.message)
        review.seek(4.2)
        try await host.wait("late") { !review.seekPending }
        XCTAssertEqual(review.reactionEvents.count,5)
        review.setCaption(at:0,speaker:"Pat",text:"Different words.")
        XCTAssertFalse(review.reactionEvents.contains { $0.label == .annoyed })
        review.deleteReview(saved.id)
        XCTAssertTrue(try host.store.history().isEmpty)
        XCTAssertFalse(review.reactionEvents.contains { $0.label == .curious })
    }
}
#endif
