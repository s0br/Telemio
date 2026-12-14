import CoreGraphics
import XCTest
@testable import Telemio

final class InspectorIntegrationTests: XCTestCase {
    func testScrubUsesCommonSourceTimeWithClampedEdges() {
        let beginning = ParticipantViewport(time: 1, duration: 80, span: 10, live: false)
        XCTAssertEqual(beginning.start, 0)
        XCTAssertEqual(beginning.end, 10)
        XCTAssertEqual(beginning.fraction(1), 0.1, accuracy: 0.0001)
        let middle = ParticipantViewport(time: 35, duration: 80, span: 30, live: false)
        XCTAssertEqual(middle.time(x: 145, width: 290), 35)
        XCTAssertEqual(middle.time(x: -1, width: 290), 20)
        XCTAssertEqual(middle.time(x: 300, width: 290), 50)
        XCTAssertNil(middle.time(x: .nan, width: 290))
        XCTAssertNil(middle.time(x: 1, width: 0))
        let last = ParticipantViewport(time: 79, duration: 80, span: 30, live: false)
        XCTAssertEqual(last.end, 80)
        XCTAssertEqual(last.start, 50)
        let short = ParticipantViewport(time: 4, duration: 16, span: 30, live: false)
        XCTAssertEqual(short.span, 16)
        let live = ParticipantViewport(time: 42.5, duration: 102, span: 30, live: true)
        XCTAssertEqual(live.start, 12.5)
        XCTAssertEqual(live.end, 42.5)
        XCTAssertNil(ParticipantViewport(time: .nan, duration: 0, span: 0, live: true).time(x: 1, width: 290))
    }

    @MainActor
    func testClickOpensRightPanelAndHistoryDoesNotSurviveLiveStop() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.inspectTrack(8)
        XCTAssertNil(session.selected)
        session.beginLiveReview(title: "Test")
        session.showSignals = false
        let face = FaceSample(id: 8, box: CGRect(x: 0.08, y: 0.1, width: 0.25, height: 0.2),
                              points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
        let frame = AnalysisFrame(time: 5, faces: [face])
        let packet = Analyzer.Packet(frame: frame, events: [], suggestion: nil, costMS: 1, boxesOnly: true)
        let mailbox = LiveMailbox()
        mailbox.send(packet, aspect: 16/9)
        session.receive(try XCTUnwrap(mailbox.take()))
        XCTAssertFalse(session.showEvents)
        session.inspectTrack(8)
        XCTAssertTrue(session.showSignals && session.showEvents)
        XCTAssertEqual(session.selected, 8)
        let index = session.participantHistory
        XCTAssertEqual(index.window(track: 8, at: 5).segments(for: .width).first?.first?.y, 25)
        XCTAssertTrue(index.window(track: 8, at: 5).segments(for: .brow).isEmpty)
        session.stopLive()
        XCTAssertNil(session.selected)
        session.inspectTrack(8)
        XCTAssertNil(session.selected)
        XCTAssertTrue(index.window(track: 8, at: 5).segments(for: .width).isEmpty)
        session.beginLiveReview(title: "Next")
        XCTAssertFalse(session.participantHistory === index)
        XCTAssertTrue(session.participantHistory.window(track: 8, at: 5).segments(for: .width).isEmpty)
    }

    @MainActor
    func testSelectionCacheReflectsReplacementEvenAtSameEventCount() async {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "Test")
        session.inspectTrack(2)
        let a = MotionEvent(track: 2, start: 1, end: 2, label: "Blink", change: 2)
        let b = MotionEvent(track: 3, start: 2, end: 3, label: "Head nod", change: 5)
        session.events = [a]
        XCTAssertEqual(session.filtered.first?.track, 2)
        session.events = [b]
        XCTAssertTrue(session.filtered.isEmpty)
        session.inspectTrack(3)
        XCTAssertEqual(session.filtered.first?.start, 2)
        session.events.append(a)
        session.inspectTrack(nil)
        XCTAssertEqual(session.filtered.count, 2)
    }
}
