import XCTest
@testable import Telemio

final class SearchWorkflowTests: XCTestCase {
    private func line(_ start: Double, _ end: Double, _ text: String = "budget", _ speaker: String = "Pat") -> TranscriptLine {
        TranscriptLine(start: start, end: end, speaker: speaker, text: text)
    }

    private func blink(_ time: Double, _ track: Int = 4) -> MotionEvent {
        MotionEvent(track: track, start: time, end: time + 0.12, label: "Blink", change: -60)
    }

    func testDisplayedScopeCannotBecomeAnotherStepOrChangeTheOrder() {
        let q = CorrelationQuery("“pilot” then higher pitch within 3s source:mic role:buyer track 4 from 2s to 8s")
        XCTAssertNil(q.unsupported)
        let description = q.explanation
        XCTAssertTrue(description.hasPrefix("“pilot” → "))
        XCTAssertEqual(description.filter { $0 == "→" }.count, 1)
        for term in ["3 s", "Track #4", "buyer captions", "Microphone", "00:02.000–00:08.000"] {
            XCTAssertTrue(description.contains(term), description)
        }
        let overlap = CorrelationQuery("blink during “pilot” track 2").explanation
        XCTAssertEqual(overlap.filter { $0 == "∩" }.count, 1)
        XCTAssertFalse(overlap.contains("4 s"))
    }

    func testInvalidAndUnavailableFiltersRemainDistinctFromNoMatch() {
        let index = CorrelationEngine(lines: [], events: [], voice: [], milestones: [])
        for token in ["source:bad", "role:observer", "role:buyer role:seller", "track missing",
                      "from 0:60 to 2:00", "from 12s", "from 2s to 1s"] {
            let query = CorrelationQuery("blink " + token)
            XCTAssertNotNil(query.unsupported, token)
            XCTAssertNil(index.unavailable(for: query), token)
        }
        for q in ["higher pitch source:app", "higher pitch source:mic", "pause source:recording",
                  "blink track 4", "blink", "“budget” role:buyer"] {
            let query = CorrelationQuery(q)
            XCTAssertNil(query.unsupported, q)
            XCTAssertNotNil(index.unavailable(for: query), q)
        }
        XCTAssertNil(CorrelationQuery.seconds("1:2:3:4"))
        XCTAssertNil(CorrelationQuery.seconds("2.5:30"))
        XCTAssertNil(CorrelationQuery.seconds("4::00"))
        XCTAssertEqual(CorrelationQuery.seconds("1:15:45.5"), 4545.5)
        XCTAssertEqual(SearchRoles(sellers: ["A"], buyers: ["A"]).role(for: "A"), .unassigned)
    }

    func testOrderingUsesStrictOnsetsAndOverlapUsesIntervals() {
        let index = CorrelationEngine(lines: [line(1, 14)], events: [blink(1), blink(11), blink(14)], voice: [], milestones: [])
        XCTAssertTrue(index.search(.init("“budget” then blink within 2s")).isEmpty)
        XCTAssertEqual(index.search(.init("blink during “budget”")).map(\.anchor), [1, 11])
        XCTAssertTrue(index.search(.init("blink track 0")).isEmpty)
        XCTAssertTrue(index.search(.init("blink track 4 track 6")).isEmpty)
    }

    private func voice(quiet: Bool, rises: Bool) -> [VoicePoint] {
        (1...45).map { tick in
            let silent = quiet && (11...32).contains(tick)
            return VoicePoint(time: Double(tick) / 10, pitchHz: silent ? nil : (rises && tick > 32 ? 140 : 100),
                              levelDB: silent ? -60 : -20)
        }
    }

    func testIndependentAudioOnsetsAndNoCrossStreamJoin() throws {
        let source = CorrelationEngine(lines: [], events: [], voice: voice(quiet: true, rises: true),
            milestones: [.init(time: 3.3, label: "Pilot requested", evidence: "", level: 1)], recordingTrack: 3)
        let query = CorrelationQuery("pause then higher pitch")
        let row = try XCTUnwrap(source.search(query).first)
        XCTAssertEqual(row.anchor, 1)
        XCTAssertEqual(row.cues.map(\.recordingTrack), [3, 3])
        XCTAssertEqual(row.cues[0].end, 3.2, accuracy: 0.001)
        XCTAssertEqual(row.cues[1].start, 3.2, accuracy: 0.001)
        XCTAssertEqual(row.cues[1].end, 3.5, accuracy: 0.001)
        XCTAssertEqual(source.search(.init("goal + higher pitch")).map(\.anchor), [3.3])
        let split = CorrelationEngine(lines: [], events: [], voice: voice(quiet: true, rises: false),
            milestones: [], live: true, microphone: voice(quiet: false, rises: true))
        XCTAssertTrue(split.search(query).isEmpty)
        XCTAssertEqual(split.search(.init("pause source:app")).first?.cues.first?.audio, .app)
        XCTAssertEqual(split.search(.init("higher pitch source:mic")).first?.cues.first?.audio, .microphone)
        XCTAssertTrue(split.search(.init("higher pitch source:recording")).isEmpty)
        XCTAssertNotNil(split.unavailable(for: .init("source:recording pitch")))
        XCTAssertTrue(split.search(.init("caption gap")).isEmpty)
    }

    func testRoleTrackTimeScopeAndQuotedOperatorWords() throws {
        let index = CorrelationEngine(lines: [line(0.2, 1, "pitch then blink"), line(5, 6, "pitch then blink", "Alex")],
            events: [blink(0.4), blink(5.5)], voice: [], milestones: [],
            roles: .init(sellers: ["Pat"], buyers: ["Alex"]))
        let constrained = CorrelationQuery("role:buyer “pitch then blink” + blink track 4 from 0:05 to 8s")
        XCTAssertFalse(constrained.ordered)
        XCTAssertEqual(constrained.required, [.caption, .motion])
        XCTAssertEqual(index.search(constrained).map(\.anchor), [5])
        XCTAssertEqual(index.search(.init("role:seller “pitch then blink” + blink")).map(\.anchor), [0.2])
        XCTAssertTrue(index.search(.init("role:buyer “pitch then blink” + blink track 2")).isEmpty)
        for invalid in ["blink from 30s to 1s", "blink from 0:60 to 2:00", "role:seller role:buyer",
                        "source:mic source:app", "blink source:unknown", "blink then blink", "“pitch” “pause”", "“pitch"] {
            XCTAssertNotNil(CorrelationQuery(invalid).unsupported, invalid)
        }
        XCTAssertEqual(HUDTime.replayTarget(5, duration: 8, within: constrained.interval), 5)
        XCTAssertEqual(HUDTime.replayTarget(0.2, duration: 8), 0)
        XCTAssertNil(HUDTime.replayTarget(9, duration: 8))
        let clipped = CorrelationEngine(lines: [line(7.8, 9)], events: [], voice: [], milestones: [], duration: 8)
        XCTAssertEqual(clipped.cues.first?.end, 8)
    }

    func testSavedSearchAndBookmarkRoundTripsWithExplicitRetention() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SavedSearchStore(directory: directory)
        let preset = SearchPreset(text: "“budget” + blink", window: 2, pitch: 10, level: 8, quiet: 0.5,
                                  direction: .after, role: .buyer, audio: nil)
        XCTAssertTrue(try store.load().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        _ = try store.save(preset)
        let restored = try XCTUnwrap(SavedSearchStore(directory: directory).load().first)
        XCTAssertEqual(restored, preset)
        let index = CorrelationEngine(lines: [line(1.45, 2, "private budget")],
            events: [blink(1.5)], voice: [], milestones: [], roles: .init(buyers: ["Pat"]))
        let match = try XCTUnwrap(index.search(restored.query).first)
        let mark = match.bookmark()
        XCTAssertEqual(mark.time, 1.45)
        XCTAssertFalse(mark.label.contains("budget"))
        let reviews = ReviewStore(directory: directory)
        try reviews.save(Review(sourceID: "test", title: "Test", bookmarks: [mark]))
        XCTAssertEqual(try reviews.history().first?.bookmarks, [mark])
        let edited = SearchPreset(id: preset.id, text: "pitch", window: 1, pitch: 10, level: 8, quiet: 0.5,
                                  direction: .before, role: nil, audio: .microphone)
        XCTAssertEqual(try store.save(edited), [edited])
        XCTAssertTrue(try store.delete(preset.id).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "searches.json").path))
        XCTAssertEqual(try reviews.history().first?.bookmarks, [mark])
    }

    func testCSVAndJSONMatchOriginsAndNeverContainSearchOrTranscript() throws {
        let index = CorrelationEngine(lines: [line(3.1, 3.6, "SECRET quoted text", "PERSONAL")],
            events: [blink(3.2)], voice: voice(quiet: true, rises: true), milestones: [], recordingTrack: 8,
            roles: .init(buyers: ["PERSONAL"]))
        let query = CorrelationQuery("role:buyer “SECRET” + blink + higher pitch")
        let report = CorrelationReport(index.search(query), query: query)
        let data = try report.json()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(json["matches"] as? [[String: Any]])
        let cues = try XCTUnwrap(rows.first?["cues"] as? [[String: Any]])
        let csv = String(decoding: report.csv(), as: UTF8.self)
        let lines = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, cues.count + 1)
        for cue in cues {
            let origin = try XCTUnwrap(cue["origin"] as? String)
            XCTAssertTrue(csv.contains("\"" + origin + "\""))
        }
        for text in [csv, String(decoding: data, as: UTF8.self)] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("SECRET"))
            XCTAssertFalse(text.contains("PERSONAL"))
            XCTAssertTrue(text.contains("Recording track 8"))
            XCTAssertTrue(text.contains("buyer"))
        }
    }

    func testLargeCaptionSearchOnBackgroundTask() async throws {
        let lines = (0..<20000).map { n in line(Double(n), Double(n) + 0.8, n == 17777 ? "unique test query" : "plain") }
        let events = [blink(17777.3)]
        let results = await Task.detached {
            let index = CorrelationEngine(lines: lines, events: events, voice: [], milestones: [])
            let moments = MomentIndex(lines: lines, events: events, marks: [], duration: 20000, live: false)
            return (index.search(.init("“unique test query” + blink")).map(\.anchor),
                    moments.matches(.motion, query: "unique test query", includeFollowing: true).map(\.time))
        }.value
        XCTAssertEqual(results.0, [17777])
        XCTAssertEqual(results.1, [17777.3])
    }
}
