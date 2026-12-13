import XCTest
@testable import Telemio

final class SignalIntegrationTests: XCTestCase {
    func testVoiceTraceFollowsBackwardSeekAndRejectsInvalidClocks() {
        var trace = VoiceTrace()
        trace.append([1.0, 2.0, 3.0, 3.0, -2.0, .nan, 2.5].map {
            VoicePoint(time: $0, pitchHz: 100, levelDB: -30)
        })
        XCTAssertEqual(trace.recent(at: 3, span: 2).map(\.time), [2, 3])
        XCTAssertEqual(trace.recent(at: 1.5).map(\.time), [1])
        XCTAssertTrue(trace.recent(at: 0).isEmpty)
        XCTAssertTrue(trace.recent(at: 22).isEmpty)
        XCTAssertTrue(trace.recent(at: .nan).isEmpty)
        trace.append((4...1500).map { VoicePoint(time: Double($0), pitchHz: nil, levelDB: nil) }, live: true)
        XCTAssertEqual(trace.points.count, 1200)
        XCTAssertEqual(trace.points.last?.time, 1500)
    }

    func testCaptionAcousticsExcludeOtherVoicesOutsideInterval() {
        var trace = VoiceTrace()
        trace.append([100, 120, 140, 160, 220, 290].enumerated().map { i, hz in
            VoicePoint(time: Double(i + 1) / 10.0, pitchHz: Double(hz), levelDB: i == 0 || i == 5 ? -3 : -20)
        })
        let cue = TranscriptLine(start: 0.1, end: 0.5, speaker: "A", text: "Fixture")
        let review = MomentIndex(lines: [cue], events: [], marks: [], duration: 2, live: false, audio: trace)
        XCTAssertEqual(review.rows.first?.acoustics, "Mix  ·  150 Hz median  ·  -20 dBFS max")
        let live = MomentIndex(lines: [cue], events: [], marks: [], duration: 2, live: true, audio: trace)
        XCTAssertNil(live.rows.first?.acoustics)
        XCTAssertNil(trace.summary(from: 0.05, to: 0.15))
        XCTAssertNil(trace.summary(from: 0.8, to: 1.2))
    }

    func testCorrectionExportRoundTripsTimesSpeakersAndUnassignedText() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let lines = [TranscriptLine(start: 0.125, end: 1, speaker: "A", text: "Review <Monday>?"),
                     TranscriptLine(start: 1, end: 3, speaker: "", text: "Sí, at 3:15.")]
        try TranscriptParser.export(lines).write(to: file)
        XCTAssertEqual(try TranscriptParser.parse(file), lines)
        XCTAssertThrowsError(try TranscriptParser.export([]))
    }

    func testIdleCaptureClockAndRenewedVideo() {
        let clock = CaptureClock()
        XCTAssertNil(clock.projected(at: 55))
        _ = clock.observe(30, screenAccepted: true, host: 50)
        XCTAssertEqual(clock.projected(at: 55), 5)
        _ = clock.observe(36, host: 56)
        _ = clock.observe(33, screenAccepted: true, host: 57)
        XCTAssertEqual(clock.projected(at: 58), 8)
        XCTAssertEqual(clock.elapsed(), 6)
    }

    func testLiveSignalInboxesAreIndependentAndBounded() throws {
        let first = LiveVoiceInbox(), second = LiveVoiceInbox()
        let tone = (0..<1600).map { Float(sin(Double($0) * 2 * .pi * 200 / 16000)) * 0.5 }
        for index in 0..<140 { first.feed(tone, at: Double(index) / 10) }
        second.feed(Array(repeating: 0, count: 1600), at: 1)
        let points = first.drain()
        XCTAssertEqual(points.count, 120)
        XCTAssertEqual(try XCTUnwrap(points.last?.pitchHz), 200, accuracy: 3)
        XCTAssertTrue(first.drain().isEmpty)
        XCTAssertNil(second.drain().first?.pitchHz)
    }

    @MainActor
    func testEmptyStartAndSourceReplacement() async {
        let desk = Session(readHistory: false)
        defer { desk.shutdown() }
        XCTAssertEqual(desk.mode, .idle)
        XCTAssertNil(desk.currentFrame)
        XCTAssertTrue(desk.voice.points.isEmpty)
        XCTAssertTrue(desk.lines.isEmpty)
        desk.load(Recording(title: "Transcript", url: URL(fileURLWithPath: "/test.vtt"), transcript: Rehearsal.lines))
        desk.duration = 42
        desk.seek(31.1)
        desk.bookmark()
        XCTAssertEqual(desk.marks.first?.time, 31.1)
        desk.choose(.assistant)
        XCTAssertTrue(desk.assistantLines.allSatisfy { $0.end <= 31.1 })
        XCTAssertEqual(desk.assistantLines.last?.speaker, "Maya")
        desk.seek(42)
        XCTAssertEqual(desk.assistantTime, 31.1)
        XCTAssertFalse(desk.assistantLines.contains { $0.speaker == "Alex" })
        desk.dismiss()
        XCTAssertTrue(desk.assistantLines.isEmpty)
        desk.beginLiveReview(title: "Synthetic room")
        XCTAssertTrue(desk.marks.isEmpty)
        XCTAssertTrue(desk.voice.points.isEmpty)
        XCTAssertTrue(desk.microphone.points.isEmpty)
        XCTAssertTrue(desk.lines.isEmpty)
        desk.stopLive()
    }

    @MainActor
    func testNotesOnlySaveKeepsMarkersBeforeSpeakerRemap() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: folder)
        let old = Milestone(time: 4, label: "Pilot requested", evidence: "", level: 2)
        try store.save(.init(sourceID: "existing", title: "Existing", milestones: [old]))
        let desk = Session(store: store)
        defer { desk.shutdown(); try? FileManager.default.removeItem(at: folder) }
        desk.load(.init(title: "Example", url: folder.appendingPathComponent("fixture.mov"),
                        transcript: [.init(start: 0, end: 4, speaker: "A", text: "Can we pilot this?")],
                        sourceID: "existing"))
        desk.goalsEnabled = false
        desk.note = "Revisited"
        desk.save()
        XCTAssertEqual(try store.history().first?.milestones, [old])
        desk.setCaption(at: 0, speaker: "", text: "No assigned speaker")
        desk.save()
        XCTAssertEqual(try store.history().first?.milestones, [old])
        desk.goalsEnabled = true
        desk.save()
        XCTAssertTrue(try XCTUnwrap(store.history().first).milestones.isEmpty)
    }

    @MainActor
    func testEditedSpeakerResetsMappingAndBookmarksPersistOnlyOnSave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ReviewStore(directory: folder)
        let desk = Session(store: store)
        defer { desk.shutdown(); try? FileManager.default.removeItem(at: folder) }
        let recording = Recording(title: "Example", url: folder.appendingPathComponent("fixture.mov"),
                                  transcript: [TranscriptLine(start: 1, end: 4, speaker: "A", text: "Can we pilot this?")],
                                  sourceID: "fixture")
        desk.load(recording)
        desk.goalsEnabled = true
        desk.duration = 5
        desk.seek(5)
        desk.buyers = ["A"]
        desk.me = "B"
        desk.bookmark()
        XCTAssertTrue(try store.history().isEmpty)
        desk.save()
        XCTAssertEqual(try store.history().first?.milestones.count, 1)
        desk.setCaption(at: 0, speaker: "B", text: " Seller correction ")
        XCTAssertEqual(desk.lines.first?.text, "Seller correction")
        XCTAssertEqual(desk.me, "")
        XCTAssertEqual(desk.coach.status, "Choose the seller side")
        desk.save()
        let saved = try XCTUnwrap(store.history().first)
        XCTAssertTrue(saved.milestones.isEmpty)
        XCTAssertEqual(saved.bookmarks, desk.marks)
        desk.closeSource()
        XCTAssertTrue(desk.marks.isEmpty)
        desk.load(recording)
        XCTAssertEqual(desk.marks, saved.bookmarks)
    }
}
