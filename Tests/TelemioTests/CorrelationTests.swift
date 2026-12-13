import XCTest
@testable import Telemio

final class CorrelationTests: XCTestCase {
    private func sample(_ i: Int, _ pitch: Double?, _ level: Double?) -> VoicePoint {
        VoicePoint(time: Double(i) / 10, pitchHz: pitch, levelDB: level)
    }

    private func mix(quietCount: Int = 22) -> [VoicePoint] {
        let cutoff = 10 + quietCount
        return (1...10).map { sample($0, 100, -20) }
            + (11...cutoff).map { sample($0, nil, -52) }
            + ((cutoff + 1)...(cutoff + 10)).map { sample($0, 130, -20) }
    }

    private func cue(_ start: Double, _ end: Double, _ text: String = "budget") -> TranscriptLine {
        TranscriptLine(start: start, end: end, speaker: "Private label", text: text)
    }

    private func movement(_ start: Double, label: String = "Blink", track: Int = 1) -> MotionEvent {
        MotionEvent(track: track, start: start, end: start + 0.15, label: label, change: -40)
    }

    private func goal(_ time: Double) -> Milestone {
        Milestone(time: time, label: "Pilot requested", evidence: "Sensitive words", level: 2)
    }

    func testMultimodalQueriesAndOrder() throws {
        let engine = CorrelationEngine(lines: [], events: [movement(2, label: "Shoulder tilt")],
                                       voice: mix(), milestones: [goal(1)])
        let rows = engine.search(.init("pause > 2s + posture + pitch change"))
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.anchor, 1, accuracy: 0.0001)
        XCTAssertEqual(row.cues.map(\.start), row.cues.map(\.start).sorted())
        let pitch = try XCTUnwrap(row.cues.first { $0.kind == .pitch })
        XCTAssertEqual(pitch.reference, 100)
        XCTAssertEqual(pitch.current, 130)
        XCTAssertEqual(pitch.change ?? 0, 30, accuracy: 0.0001)
        XCTAssertNil(pitch.track)
        XCTAssertEqual(row.cues.first { $0.kind == .posture }?.track, 1)
        XCTAssertEqual(engine.search(.init("pause > 2s then posture then higher pitch")).count, 1)
        XCTAssertTrue(engine.search(.init("pitch then posture")).isEmpty)
        XCTAssertEqual(engine.search(.init("pitch after posture")).count, 1)
        XCTAssertTrue(engine.search(.init("pause > 2s + posture + pitch within 1s")).isEmpty)
        XCTAssertTrue(engine.search(.init("pitch > 30%")).isEmpty)
        XCTAssertEqual(engine.search(.init("higher pitch ≥ 30%")).count, 1)
        XCTAssertTrue(engine.search(.init("lower pitch")).isEmpty)
        XCTAssertEqual(engine.search(.init("goal + pitch")).count, 1)
        XCTAssertEqual(engine.search(.init("paused for more than two seconds then posture then higher pitch")).count, 1)
    }

    func testQuietNeedsObservedAudioAndStrictThreshold() {
        let exact = CorrelationEngine(lines: [], events: [], voice: mix(quietCount: 20), milestones: [])
        XCTAssertEqual(exact.search(.init("pause ≥ 2s")).count, 1)
        XCTAssertTrue(exact.search(.init("pause > 2s")).isEmpty)
        var missing = mix()
        missing[15] = sample(16, nil, nil)
        let unknown = CorrelationEngine(lines: [], events: [], voice: missing, milestones: [])
        XCTAssertTrue(unknown.search(.init("pause")).isEmpty)
        missing.remove(at: 15)
        let dropped = CorrelationEngine(lines: [], events: [], voice: missing, milestones: [])
        XCTAssertTrue(dropped.search(.init("pause")).isEmpty)
        let incomplete = CorrelationEngine(lines: [], events: [], voice: mix(), milestones: [], through: 3.2)
        XCTAssertTrue(incomplete.search(.init("pause")).isEmpty)
    }

    func testCaptionCoverageSeparateFromMeasuredQuiet() {
        let lines = [cue(5, 7), cue(0, 2.5), cue(1, 2)]
        let offline = CorrelationEngine(lines: lines, events: [], voice: [], milestones: [])
        XCTAssertEqual(offline.search(.init("caption gap > 2s")).first?.anchor, 2.5)
        XCTAssertTrue(offline.search(.init("pause")).isEmpty)
        let live = CorrelationEngine(lines: lines, events: [], voice: [], milestones: [], live: true)
        XCTAssertTrue(live.search(.init("gap")).isEmpty)
        XCTAssertEqual(live.search(.init("budget")).map(\.anchor), [2, 2.5, 7])
    }

    func testAIMeasurementsAreBoundedRedactedAndCausal() {
        let lines = [cue(0, 0.7), cue(1.2, 2)]
        let marks = [goal(2), Milestone(time: 2, label: "User note", evidence: "Private", level: 1)]
        let context = CorrelationEngine.context(lines: lines, events: [movement(1), movement(4, label: "Head nod")],
                                                voice: mix(), milestones: marks, through: 2)
        XCTAssertTrue(context.contains("Blink"))
        XCTAssertTrue(context.contains("Pilot requested"))
        XCTAssertTrue(context.contains("100 Hz"))
        XCTAssertTrue(context.contains("Caption gap"))
        for value in ["Head nod", "130 Hz", "Private", "budget", "User note", "Sensitive words"] {
            XCTAssertFalse(context.contains(value))
        }
        let live = CorrelationEngine.context(lines: lines, events: [], voice: [], milestones: [],
                                             through: 2, live: true)
        XCTAssertTrue(live.isEmpty)
        let recent = CorrelationEngine.context(lines: [], events: [movement(1)], voice: [], milestones: [],
                                               through: 30, span: 8)
        XCTAssertTrue(recent.isEmpty)
    }

    func testTextSearchTrackAndTemporalSides() {
        let engine = CorrelationEngine(lines: [cue(2, 2.6, "The budget is set")],
            events: [movement(1, track: 7), movement(3, track: 5)], voice: [], milestones: [])
        let before = engine.search(.init("“Budget” + blink track 7", direction: .before))
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before.first?.cues.compactMap(\.track), [7])
        XCTAssertTrue(engine.search(.init("“Budget” + blink track 7", direction: .after)).isEmpty)
        XCTAssertEqual(engine.search(.init("“budget” + blink", direction: .after)).first?.cues.compactMap(\.track), [5])
        XCTAssertTrue(engine.search(.init("missing phrase")).isEmpty)
    }

    func testReportRedactsCaptionsAndUntrustedLabels() throws {
        let lines = [cue(0, 1, "Private transcript")]
        let engine = CorrelationEngine(lines: lines, events: [movement(0.3, label: "=PRIVATE()")],
                                       voice: mix(), milestones: [goal(1)])
        let query = CorrelationQuery("Private transcript")
        let report = CorrelationReport(engine.search(query), query: query)
        XCTAssertEqual(report.matches.count, 1)
        let json = try report.json()
        _ = try JSONSerialization.jsonObject(with: json)
        let csv = report.csv()
        for bytes in [json, csv] {
            let text = String(decoding: bytes, as: UTF8.self)
            XCTAssertTrue(text.contains("Pilot requested"))
            XCTAssertFalse(text.localizedStandardContains("private"))
            XCTAssertFalse(text.contains("Sensitive words"))
        }
        XCTAssertTrue(String(decoding: csv, as: UTF8.self).hasPrefix("sequence,anchor_s,source"))
    }

    func testDistinctChannelsAndRepeatedPatterns() throws {
        let recordings = CorrelationEngine(lines: [cue(1, 2), cue(10, 11), cue(20, 21)],
            events: [movement(2), movement(11)], voice: [], milestones: [])
        let rows = recordings.search(.init("blink + caption"))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(try XCTUnwrap(rows.first).signature, try XCTUnwrap(rows.last).signature)
        let standalone = CorrelationEngine(lines: [], events: [movement(1), movement(2)],
                                           voice: [], milestones: [])
        XCTAssertTrue(standalone.search(.init()).isEmpty)
        XCTAssertEqual(standalone.search(.init("blink")).count, 2)
    }

    func testCoincidentCaptionsKeepRequiredEvidenceAndRejectMissingData() throws {
        let lines = (0..<500).map { cue(0, 1, "Caption \($0)") } + [cue(.nan, 1)]
        let events = [movement(0.4), movement(.nan), movement(-1), movement(1, track: 0)]
        let engine = CorrelationEngine(lines: lines, events: events, voice: [], milestones: [goal(0.8)])
        XCTAssertEqual(engine.cues.count, 502)
        let row = try XCTUnwrap(engine.search(.init("blink + goal + caption")).first)
        XCTAssertLessThanOrEqual(row.cues.count, 14)
        XCTAssertTrue(row.cues.contains { $0.kind == .goal })
        XCTAssertTrue(row.cues.contains { $0.kind == .motion })
    }

    func testTargetedGoalsIndependentSlopesAndUnsupportedExpressions() {
        let proposal = Milestone(time: 1, label: "Seller proposed a step", evidence: "Private", level: 0)
        let index = CorrelationEngine(lines: [], events: [], voice: mix(), milestones: [goal(2), proposal])
        XCTAssertEqual(index.search(.init("proposal")).map(\.anchor), [1])
        XCTAssertTrue(index.search(.init("objection")).isEmpty)
        let query = CorrelationQuery("pitch increased + lower volume")
        XCTAssertEqual(query.pitchSlope, 1)
        XCTAssertEqual(query.levelSlope, -1)
        XCTAssertNotNil(CorrelationQuery("pitch > 120 Hz").unsupported)
        XCTAssertTrue(index.search(.init("pause < 2s")).isEmpty)
    }

    func testPeakTimesAreLinkedToValidEventBounds() throws {
        var blink = movement(2)
        blink.peakTime = 2.05
        var invalid = movement(4)
        invalid.peakTime = 99
        let index = CorrelationEngine(lines: [], events: [blink, invalid], voice: [], milestones: [])
        XCTAssertEqual(index.cues.first?.peakTime, 2.05)
        XCTAssertNil(index.cues.last?.peakTime)
        let report = CorrelationReport(index.search(.init("blink")), query: .init("blink"))
        XCTAssertTrue(String(decoding: report.csv(), as: UTF8.self).contains("2.05000"))
        XCTAssertTrue(String(decoding: try report.json(), as: UTF8.self).contains("peakTime"))
    }
}
