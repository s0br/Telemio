import XCTest
@testable import Telemio

final class WorkflowTests: XCTestCase {
    func testDragFinishesAtTheLastRequestedTime() {
        var seeks = SeekQueue()
        XCTAssertEqual(seeks.request(5), 5)
        XCTAssertNil(seeks.request(17))
        XCTAssertNil(seeks.request(11))
        XCTAssertEqual(seeks.finish(), 11)
        XCTAssertNil(seeks.request(8))
        XCTAssertNil(seeks.request(11))
        XCTAssertNil(seeks.finish())
        XCTAssertNil(seeks.active)
    }

    func testCallbackDelayAndPresentationDelayAreDistinct() throws {
        let timer = CaptureTiming()
        timer.input(frame: 0, host: 210, presentation: 209.97)
        let first = try XCTUnwrap(timer.receive(0, host: 210.05))
        XCTAssertEqual(first.ageMS, 50, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(first.sourceAgeMS), 80, accuracy: 0.001)
        timer.input(frame: 0.5, host: 210.5, presentation: 0.5)
        XCTAssertNil(timer.receive(0.5, host: 210.6)?.sourceAgeMS)
        timer.input(frame: 1, host: 211, presentation: 210.94)
        let last = try XCTUnwrap(timer.receive(1, host: 211.07))
        XCTAssertEqual(try XCTUnwrap(last.sourceP95MS), 130, accuracy: 0.001)
    }

    @MainActor
    func testLiveRoleConfirmationPreservesUtteranceClock() async {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Role confirmation")
        let line = TranscriptLine(start: 1.2, end: 5.6, speaker: "", text: "Can we run a pilot?")
        session.appendLiveTranscript([line])
        session.reviewLine(line)
        session.isBuyer = true
        session.appendLiveTranscript([TranscriptLine(start: 6, end: 7, speaker: "", text: "Next")])
        session.logQuote()
        XCTAssertEqual(session.lines.count, 2)
        XCTAssertEqual(session.lines.first?.start, 1.2)
        XCTAssertEqual(session.lines.first?.end, 5.6)
        XCTAssertEqual(session.lines.first?.speaker, "Buyer")
        XCTAssertEqual(session.coach.milestones.last?.time, 5.6)
    }

    @MainActor
    func testPreselectedGoalSurvivesOpeningMovieAndObserverIsUnassigned() async {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.goal = "Qualify budget"
        let line = TranscriptLine(start: 1, end: 3, speaker: "J", text: "Our budget is $3000.")
        session.load(Recording(title: "Demo", url: URL(fileURLWithPath: "/fixture.mp4"), transcript: [line]))
        session.duration = 6
        session.seek(5)
        session.assign("Host", to: .selfSpeaker)
        session.assign("K", to: .buyer)
        XCTAssertEqual(session.goal, "Qualify budget")
        XCTAssertTrue(session.coach.milestones.isEmpty)
        session.assign("J", to: .buyer)
        XCTAssertEqual(session.coach.status, "Budget stated")
        session.seek(2)
        XCTAssertTrue(session.coach.milestones.isEmpty)
    }
}
