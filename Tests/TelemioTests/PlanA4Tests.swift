import XCTest
@testable import Telemio

final class PlanA4Tests: XCTestCase {
    private let line = TranscriptLine(start: 3, end: 6, speaker: "Pat", text: "Setup has been frustrating, but I’m interested in a pilot.")

    private func statement(_ line: TranscriptLine, label: ReactionLabel, topic: String, track: Int?) -> ReactionEvent {
        let anchor = SalesAnchor(line)
        let id = ReactionEvent.key(anchor, label: label, topic: topic, resolved: false)
        return ReactionEvent(id: id, start: line.start, end: line.end, label: label, topic: topic,
                             evidence: .expressed, anchor: anchor, track: track)
    }

    func testNoPrematureExpressionAndNoLeakBetweenFaces() {
        let setup = statement(line, label: .frustrated, topic: "setup", track: 3)
        let pilot = statement(line, label: .interested, topic: "pilot", track: 3)
        let later = TranscriptLine(start: 30, end: 32, speaker: "Pat", text: "I’m bored with this demo.")
        let demo = statement(later, label: .bored, topic: "demo", track: nil)
        let events = [setup, pilot, demo]
        func projection(_ t: Double, _ track: Int?) -> ReactionLaneContent {
            ReactionLaneContent(events: events, track: track, time: t, span: 30)
        }
        XCTAssertTrue(projection(5.999, 3).entries.isEmpty)
        XCTAssertEqual(ReactionLaneContent.latest(projection(6, 3).entries), [setup, pilot])
        XCTAssertTrue(projection(6, 4).entries.isEmpty)
        XCTAssertTrue(projection(30, 3).unlinked.isEmpty)
        XCTAssertEqual(projection(32, 3).unlinked, [demo])
        XCTAssertEqual(projection(32, 4).unlinked, [demo])
        XCTAssertTrue(projection(32, 4).entries.isEmpty)
        XCTAssertEqual(projection(32, nil).entries, events)
        XCTAssertTrue(projection(32, nil).unlinked.isEmpty)
    }

    func testExpiredLiveEvidenceAndDismissal() {
        let setup = statement(line, label: .frustrated, topic: "setup", track: 2)
        var other = statement(line, label: .curious, topic: "pilot", track: 2)
        other.decision = .dismissed
        let history = ReactionLaneContent(events: [setup, other], track: 2, time: 40, span: 10)
        let live = ReactionLaneContent(events: [setup, other], track: 2, time: 40, span: 10, live: true)
        XCTAssertEqual(history.entries, [setup])
        XCTAssertTrue(history.markers.isEmpty)
        XCTAssertTrue(live.entries.isEmpty)
        XCTAssertNil(history.nearest(.nan))
    }

    func testHistorySelectsRequestedSpeakerAcrossTiedAndAdjacentEnds() {
        let setup = statement(line, label: .frustrated, topic: "setup", track: nil)
        let pilot = statement(line, label: .interested, topic: "pilot", track: nil)
        for end in [6.0, 6.025] {
            let other = TranscriptLine(start: 3, end: end, speaker: "Bob", text: "I'm interested in a pilot.")
            let bob = statement(other, label: .interested, topic: "pilot", track: nil)
            let lines = [line, other]
            XCTAssertTrue(ReactionLaneContent.historyTitle(pilot, lines: lines).contains("Pat"))
            XCTAssertTrue(ReactionLaneContent.historyTitle(bob, lines: lines).contains("Bob"))
            let cursor = ReactionLaneContent.target(pilot, duration: 10)
            let events = [setup, pilot, bob]
            let overview = ReactionLaneContent(events: events, track: nil, time: cursor, span: 30)
            let inspector = ReactionLaneContent(events: events, track: 4, time: cursor, span: 30)
            XCTAssertTrue(inspector.entries.isEmpty)
            for group in [overview.entries, inspector.unlinked] {
                XCTAssertEqual(ReactionLaneContent.latest(group, preferring: pilot.id), [pilot, setup])
                XCTAssertEqual(ReactionLaneContent.latest(group, preferring: bob.id), [bob])
            }
            let early = ReactionLaneContent(events: events, track: nil, time: 5.99, span: 30, duration: 10)
            XCTAssertTrue(ReactionLaneContent.latest(early.entries, preferring: pilot.id).isEmpty)
        }
    }

    func testHistorySelectionExpiresOnPlaybackScrubTrackOrTranscriptChange() {
        let revision = UUID()
        let selection = ReactionLaneContent.Selection(id: "picked", target: 6.05, track: 3, revision: revision)
        XCTAssertTrue(selection.applies(at: 2, playing: false, seeking: true, track: 3, revision: revision))
        XCTAssertTrue(selection.applies(at: 6.05, playing: false, seeking: false, track: 3, revision: revision))
        XCTAssertFalse(selection.applies(at: 6.05, playing: true, seeking: false, track: 3, revision: revision))
        XCTAssertFalse(selection.applies(at: 6.07, playing: false, seeking: false, track: 3, revision: revision))
        XCTAssertFalse(selection.applies(at: 6.05, playing: false, seeking: false, track: 4, revision: revision))
        XCTAssertFalse(selection.applies(at: 6.05, playing: false, seeking: false, track: 3, revision: UUID()))
    }

    func testTimestampsAndIndependentManualMarks() {
        let item = statement(line, label: .frustrated, topic: "setup", track: 3)
        let mark = ReactionEvent(id: "a", start: 8.9, end: 9, label: .hesitant, topic: "",
                                 evidence: .reviewer, anchor: nil, decision: .accepted, track: 3)
        let content = ReactionLaneContent(events: [mark, item], track: 3, time: 9, span: 6)
        XCTAssertEqual(ReactionLaneContent.latest(content.entries), [mark])
        XCTAssertEqual(content.nearest(0.5), item)
        XCTAssertEqual(content.nearest(1), mark)
        XCTAssertEqual(ReactionLaneContent.target(item, duration: 60), 6.05, accuracy: 0.001)
        XCTAssertEqual(ReactionLaneContent.target(mark, duration: 9), 9)
        XCTAssertEqual(ReactionDraft.cleanTopic("   pilot   "), "pilot")
        XCTAssertNil(ReactionDraft.cleanTopic("one\ntwo"))
        XCTAssertNil(ReactionDraft.cleanTopic(String(repeating: "a", count: 81)))
    }

    func testTurnLinksRequireAReviewedWindowAndVisibleTrack() {
        var item = statement(line, label: .interested, topic: "pilot", track: nil)
        func action(at time: Double, track: Int = 3, visible: Bool = true, live: Bool = false,
                    seeking: Bool = false, valid: Bool = true) -> TurnLinkAction {
            TurnLinkAction.evaluate(item, line: valid ? line : nil, track: track, now: time,
                                    visible: visible, live: live, seeking: seeking)
        }
        XCTAssertEqual(action(at: 6, visible: false), .findFace)
        XCTAssertEqual(action(at: 5.99), .findTurn)
        XCTAssertEqual(action(at: 6.1, seeking: true), .findTurn)
        XCTAssertEqual(action(at: 6.1, valid: false), .stale)
        XCTAssertEqual(action(at: 6.1), .attach)
        XCTAssertEqual(action(at: 7.001, live: true), .expired)
        XCTAssertEqual(action(at: 7.001), .findTurn)
        item.track = 3
        XCTAssertEqual(action(at: 6.1), .detach)
        XCTAssertEqual(action(at: 6.1, track: 4), .stale)
    }
}
