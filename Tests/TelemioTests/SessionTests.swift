import XCTest
@testable import Telemio

final class SessionTests: XCTestCase {
    func testDemoUsesFiveRealRustTracksAndBoundedTrace() {
        let sample = Rehearsal.build()
        let trace = sample.frames.nearby(at: 31.1)
        XCTAssertEqual(trace.last?.faces.map(\.id), [1, 2, 3, 4, 5])
        XCTAssertTrue(trace.allSatisfy { $0.time > 28.1 && $0.time <= 31.1 })
        XCTAssertTrue(sample.frames[0].faces.allSatisfy { $0.brow == nil })
        XCTAssertTrue(trace.last?.faces.allSatisfy { $0.brow != nil } == true)
        XCTAssertFalse(sample.events.isEmpty)
        XCTAssertTrue(sample.frames.nearby(at: 50).isEmpty)
        XCTAssertTrue(sample.frames.nearby(at: -0.25).isEmpty)
    }

    func testOverlappingCaptionsUseCurrentSpeaker() {
        let first = TranscriptLine(start: 0, end: 10, speaker: "A", text: "Yes")
        let interjection = TranscriptLine(start: 4, end: 5, speaker: "B", text: "Sure")
        let track = CaptionTrack([interjection, first])
        XCTAssertEqual(track.active(at: 4.5), interjection)
        XCTAssertEqual(track.active(at: 5.1), first)
        XCTAssertEqual(track.completed(at: 4.5), 0)
        XCTAssertEqual(track.completed(at: 6.5), 1)
        XCTAssertEqual(track.completed(at: 10), 2)
    }

    @MainActor
    func testReplaySeekAndGoalBoundaries() async {
        let desk = Session(readHistory: false)
        defer { desk.shutdown() }
        desk.load(Recording(title: "Test", url: URL(fileURLWithPath: "/fixture.vtt"), transcript: Rehearsal.lines))
        desk.goalsEnabled = true
        desk.buyers = ["Daniel","Priya","Maya","Alex"]
        desk.me = "Sam"
        desk.duration = 42
        desk.seek(31.1)
        XCTAssertEqual(desk.coach.status, "Next step open")
        XCTAssertEqual(desk.coach.milestones.last?.label, "Pilot requested")
        desk.seek(42)
        XCTAssertEqual(desk.coach.status, "Owner and date set")
        desk.seek(31.1)
        XCTAssertFalse(desk.coach.milestones.contains { $0.time > 31.1 })
        desk.goal = "Qualify budget"
        XCTAssertEqual(desk.coach.status, "Budget stated")
        desk.seek(6)
        XCTAssertTrue(desk.coach.milestones.isEmpty)
        desk.seek(-5)
        XCTAssertEqual(desk.time, 0)
        desk.closeSource()
        XCTAssertTrue(desk.lines.isEmpty)
        desk.save()
        XCTAssertTrue(desk.history.isEmpty)
    }

    @MainActor
    func testStopKeepsReviewAndDoesNotSaveRawQuotes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let session = Session(store: store)
        defer { session.shutdown(); try? FileManager.default.removeItem(at: dir) }
        session.beginLiveReview(title: "Fixture")
        session.goalsEnabled = true
        let box = LiveMailbox()
        func send(_ t: Double, _ quote: String? = nil) {
            box.send(.init(frame: .init(time: t, faces: []), events: [], suggestion: quote, costMS: 30),
                     aspect: 1.6, preview: nil)
        }
        send(10, "Can we run a pilot?")
        send(11)
        session.receive(try XCTUnwrap(box.take()))
        XCTAssertNil(box.take())
        session.useCaption()
        send(30)
        session.receive(try XCTUnwrap(box.take()))
        session.logQuote()
        XCTAssertEqual(session.lines.first?.end, 10)
        session.isBuyer = false
        session.quote = "I'll schedule the kickoff on Wednesday."
        session.logQuote()
        session.goal = "Start a pilot"
        XCTAssertNil(session.coach.talkShare)
        XCTAssertEqual(session.coach.milestones.last?.label, "Pilot requested")
        session.note = "Send the quote"
        session.stopLive(reason: "Window closed")
        XCTAssertTrue(session.liveEnded)
        XCTAssertNil(session.liveImage)
        XCTAssertTrue(session.trace.isEmpty)
        XCTAssertEqual(session.note, "Send the quote")
        XCTAssertEqual(session.lines.count, 2)
        XCTAssertTrue(try store.history().isEmpty)
        session.save()
        var saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.milestones.first?.evidence, "")
        saved.agreed = true
        session.persist(saved)
        XCTAssertEqual(try store.history().count, 1)
        XCTAssertEqual(try store.history().first?.agreed, true)
        session.deleteReview(saved.id)
        XCTAssertTrue(try store.history().isEmpty)
    }

    @MainActor
    func testRevisedEvidenceCanBeClearedWithSellersOnly() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let session = Session(store: store)
        defer { session.shutdown(); try? FileManager.default.removeItem(at: dir) }
        session.load(Recording(title: "Example", url: dir.appendingPathComponent("absent.mov"), sourceID: "test"))
        session.duration = 40
        session.goalsEnabled = true
        session.lines = [TranscriptLine(start: 1, end: 4, speaker: "Buyer", text: "Can we pilot this?")]
        session.buyers = ["Buyer"]
        session.sellers = ["Agent"]
        session.save()
        XCTAssertEqual(try store.history().first?.milestones.count, 1)
        session.lines = [TranscriptLine(start: 1, end: 4, speaker: "Buyer", text: "Hello there.")]
        session.buyers = ["Buyer"]
        session.sellers = ["Agent"]
        session.save()
        XCTAssertEqual(try store.history().first?.milestones.count, 0)
    }

    @MainActor
    func testReopeningWithoutTranscriptPreservesMarkers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let previous = Milestone(time: 4, label: "Pilot requested", evidence: "", level: 2)
        try store.save(.init(sourceID: "test", title: "Example", milestones: [previous]))
        let session = Session(store: store)
        defer { session.shutdown(); try? FileManager.default.removeItem(at: dir) }
        session.load(Recording(title: "Example", url: dir.appendingPathComponent("absent.mov"), sourceID: "test"))
        session.goalsEnabled = true
        session.agreed = false
        session.save()
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.milestones, [previous])
        XCTAssertEqual(saved.agreed, false)
    }

    @MainActor
    func testDisabledGoalsDoNotProcessOrSave() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: dir)
        let session = Session(store: store)
        defer { session.shutdown(); try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(session.goalsEnabled)
        session.goalsEnabled = false
        session.beginLiveReview(title: "Clip")
        session.appendLiveTranscript([.init(start: 0, end: 5, speaker: "", text: "Hello")])
        session.quote = "Can we run a pilot?"
        session.logQuote()
        XCTAssertEqual(session.lines.last?.speaker, "")
        XCTAssertFalse(session.goalsEnabled)
        session.buyers = ["Daniel","Priya","Maya","Alex"]
        session.lines = Rehearsal.lines
        session.me = "Sam"
        session.appendLiveTranscript([.init(start: 41, end: 42, speaker: "", text: "Goodbye")])
        XCTAssertTrue(session.coach.milestones.isEmpty)
        session.goalsEnabled = true
        XCTAssertFalse(session.coach.milestones.isEmpty)
        session.agreed = true
        session.goalsEnabled = false
        XCTAssertTrue(session.coach.milestones.isEmpty)
        XCTAssertTrue(session.endCoach.milestones.isEmpty)
        session.note = "Listen again at 5 seconds"
        session.save()
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertEqual(saved.notes, session.note)
        XCTAssertTrue(saved.goal.isEmpty)
        XCTAssertTrue(saved.milestones.isEmpty)
        XCTAssertNil(saved.agreed)
    }
}
