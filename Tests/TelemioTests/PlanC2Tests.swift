import XCTest
@testable import Telemio

final class PlanC2Tests: XCTestCase {
    private let first = TranscriptLine(start: 1, end: 2, speaker: "Pat", text: "Private frustrating setup.")
    private let change = CorrelationQuery("frustration followed by interest topic:setup within 12s")

    private func review(_ line: TranscriptLine, _ label: ReactionLabel, topic: String = "setup",
                        track: Int? = 2, epoch: UInt64? = 3, decision: ReactionDecision = .accepted,
                        resolved: Bool = false) -> SearchReaction {
        let event = ReactionEvent(id: "private-id-" + label.rawValue, start: line.start, end: line.end,
                                  label: label, topic: topic, evidence: .expressed, anchor: SalesAnchor(line),
                                  resolved: resolved, decision: decision, track: track)
        return SearchReaction(event: event, epoch: epoch)
    }

    private func index(speaker: String = "Pat", at: Double = 6, topic: String = "setup",
                       track: Int? = 2, epoch: UInt64? = 3, decision: ReactionDecision = .accepted,
                       resolved: Bool = false, through: Double = 100, blink: UInt64 = 3) -> CorrelationEngine {
        let next = TranscriptLine(start: at, end: at + 1, speaker: speaker, text: "Private interest.")
        let event = MotionEvent(track: 2, start: 1.1, end: 1.25, label: "Blink", change: -45, sourceEpoch: blink)
        let reviews = [review(first, .frustrated),
                       review(next, .interested, topic: topic, track: track, epoch: epoch, decision: decision, resolved: resolved)]
        return CorrelationEngine(lines: [first, next], events: [event], voice: [], milestones: [], through: through,
                                 roles: SearchRoles(buyers: ["Pat"]), reactions: reviews)
    }

    func testOrderedChangePreservesExactTurns() throws {
        let engine = index()
        let match = try XCTUnwrap(engine.search(change).first)
        XCTAssertEqual(match.anchor, 1)
        XCTAssertEqual(match.cues.map(\.start), [1, 6])
        XCTAssertEqual(match.cues.map(\.end), [2, 7])
        XCTAssertEqual(match.cues.compactMap { $0.reaction?.label }, [.frustrated, .interested])
        XCTAssertEqual(engine.search(CorrelationQuery("interested after frustrated topic:setup within 5s")).count, 1)
        XCTAssertTrue(engine.search(CorrelationQuery("interested then frustrated within 10s")).isEmpty)
        XCTAssertTrue(engine.search(CorrelationQuery("frustrated then interested within 4s")).isEmpty)
        XCTAssertTrue(engine.search(CorrelationQuery("frustrated then interested topic:pricing within 12s")).isEmpty)
        XCTAssertNotNil(CorrelationQuery("interested + frustrated").unsupported)
        XCTAssertNotNil(CorrelationQuery("reaction:invented").unsupported)
        XCTAssertNotNil(CorrelationQuery("reaction evidence:unknown").unsupported)
    }

    func testNoInferredTransitionAcrossChangesOrMissingEvidence() {
        let excluded = [index(speaker: "Sam"), index(at: 33), index(topic: "pricing"), index(track: 4),
                        index(track: nil), index(epoch: 4), index(epoch: nil), index(decision: .suggested),
                        index(decision: .dismissed), index(resolved: true), index(through: 6.9)]
        for engine in excluded { XCTAssertTrue(engine.search(change).isEmpty) }
        let edited = TranscriptLine(start: 1, end: 2, speaker: "Sam", text: first.text)
        let stale = CorrelationEngine(lines: [edited], events: [], voice: [], milestones: [],
                                      reactions: [review(first, .frustrated)])
        XCTAssertTrue(stale.search(CorrelationQuery("reactions")).isEmpty)
    }

    func testReviewedRolesAndSynchronizedTrackFilters() {
        let engine = index()
        XCTAssertEqual(engine.search(CorrelationQuery("role:buyer track 2 frustrated during blink")).count, 1)
        XCTAssertTrue(index(blink: 7).search(CorrelationQuery("blink during frustrated")).isEmpty)
        XCTAssertTrue(engine.search(CorrelationQuery("frustrated role:seller")).isEmpty)
        XCTAssertTrue(engine.search(CorrelationQuery("frustrated track 4")).isEmpty)
        XCTAssertTrue(engine.search(CorrelationQuery("frustrated evidence:reviewer")).isEmpty)
        XCTAssertEqual(engine.search(CorrelationQuery("topic:setup evidence:expressed")).count, 2)
        XCTAssertEqual(engine.search(CorrelationQuery("role:buyer frustrated then blink")).count, 1)
        XCTAssertTrue(engine.search(CorrelationQuery("frustrated + pitch source:mic")).isEmpty)
    }

    func testReviewCanOnlyJoinTheSelectedMeasuredInput() throws {
        let mic = (1...45).map { tick in
            VoicePoint(time: Double(tick) / 10, pitchHz: tick > 32 ? 140 : 100, levelDB: -20)
        }
        let engine = CorrelationEngine(lines: [first], events: [], voice: [], milestones: [], live: true,
                                       microphone: mic, reactions: [review(first, .frustrated)])
        let row = try XCTUnwrap(engine.search(CorrelationQuery("frustrated then higher pitch source:mic")).first)
        XCTAssertEqual(row.cues.map(\.kind), [.reaction, .pitch])
        XCTAssertEqual(row.cues.last?.audio, .microphone)
        XCTAssertTrue(engine.search(CorrelationQuery("frustrated then higher pitch source:app")).isEmpty)
    }

    func testOrdinaryQueriesKeepOriginalTimesAndNoReviewMetadata() {
        let engine = index()
        let plain = CorrelationEngine(lines: [first], events: [
            MotionEvent(track: 2, start: 1.1, end: 1.25, label: "Blink", change: -45, sourceEpoch: 3)
        ], voice: [], milestones: [])
        for raw in ["blink", "blink during “setup”", "“setup” then blink"] {
            let query = CorrelationQuery(raw)
            XCTAssertEqual(engine.search(query).map(\.anchor), plain.search(query).map(\.anchor))
            XCTAssertFalse(engine.search(query).flatMap(\.cues).contains { $0.kind == .reaction })
        }
        XCTAssertEqual(engine.search(CorrelationQuery("“interest”")).first?.anchor, 6)
    }

    func testExportRequiresOptInAndRedactsSourceData() throws {
        let matches = index().search(change)
        XCTAssertEqual(matches.count, 1)
        let omitted = CorrelationReport(matches, query: change)
        XCTAssertTrue(omitted.matches.isEmpty)
        for data in [try omitted.json(), omitted.csv()] {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).lowercased().contains("reaction"))
        }
        let included = CorrelationReport(matches, query: change, includeReactions: true)
        for data in [try included.json(), included.csv()] {
            let text = String(decoding: data, as: UTF8.self).lowercased()
            XCTAssertTrue(text.contains("frustrated"))
            XCTAssertTrue(text.contains("expressed"))
            for word in ["setup", "private", "pat", "anchorid", "excerpt"] { XCTAssertFalse(text.contains(word), word) }
        }
        let json = String(decoding: try included.json(), as: UTF8.self)
        XCTAssertFalse(json.contains("\"current\""))
        let csv = String(decoding: included.csv(), as: UTF8.self)
        XCTAssertTrue(csv.contains(",2,,,,\"\""))
    }

    func testCSVNeutralizesLeadingWhitespaceAndFormula() {
        let cue = CorrelationEngine.Cue(kind: .goal, start: 1, end: 1, label: " \t=1+2")
        let report = CorrelationReport([.init(id: 1, anchor: 1, cues: [cue])], query: CorrelationQuery("goal"))
        XCTAssertTrue(String(decoding: report.csv(), as: UTF8.self).contains("\"' \t=1+2\""))
    }
}
