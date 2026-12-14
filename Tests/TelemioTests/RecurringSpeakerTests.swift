import XCTest
@testable import Telemio

final class RecurringSpeakerTests: XCTestCase {
    private func turn(_ s: Double, _ e: Double, track: Int = 1, epoch: UInt64 = 1, speaker: String = "id-a", confirmed: Bool = false) -> RecurringSpeaker.Turn { .init(start: s, end: e, track: track, epoch: epoch, speaker: speaker, confirmed: confirmed) }

    func testCorroborationConfirmedAndOrderIndependence() {
        let cur = turn(20, 22)
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [], through: 22), .single)
        let earlier = [turn(12, 14, confirmed: true), turn(6, 8, speaker: " ID-A ", confirmed: false)]
        let forward = RecurringSpeaker.assess(cur, earlier: earlier, through: 22)
        let reversed = RecurringSpeaker.assess(cur, earlier: earlier.reversed(), through: 22)
        XCTAssertEqual(forward, .corroborated(total: 3, confirmed: 1))
        XCTAssertEqual(forward, reversed)
    }

    func testBlankAndGenericRoles() {
        let blankCur = turn(10, 12, speaker: " ")
        XCTAssertEqual(RecurringSpeaker.assess(blankCur, earlier: [turn(4, 6, speaker: "", confirmed: true)], through: 12), .corroborated(total: 2, confirmed: 1))
        for role in ["buyer", "speaker", "unassigned", "observer", "me", "Speaker 1"] {
            let cur = turn(10, 12, speaker: role)
            XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [turn(4, 6, speaker: role), turn(4, 6, track: 2, speaker: role)], through: 12), .single)
        }
    }

    func testConflictsAndEpochStaleIsolation() {
        let cur = turn(20, 22)
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [turn(10, 12, track: 2)], through: 22), .conflict)
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [turn(10, 12, speaker: "id-b")], through: 22), .conflict)
        let isolated = [turn(10, 12, track: 2, epoch: 2), turn(1, 3, speaker: "id-b"), turn(12, 14)]
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: isolated, through: 22), .corroborated(total: 2, confirmed: 0))
    }

    func testExclusionsDedupAndBoundedCount() {
        let cur = turn(20, 22)
        let noisy = [
            turn(1, 3), turn(12, 12), turn(.nan, 15), turn(21, 23), turn(19.6, 19.9),
            turn(10, 12), turn(10, 12, confirmed: true), turn(12.2, 13.5)
        ]
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: noisy, through: 22), .corroborated(total: 2, confirmed: 1))
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [turn(19, 21)], through: 22), .conflict)
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [turn(9, 12, track: 0)], through: 22), .single)
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [turn(9, 12)], through: 21.9), .conflict)
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: [turn(9, 12)], through: 30), .conflict)
        let many = (0..<12).map { turn(Double($0) * 1.2 + 4.0, Double($0) * 1.2 + 4.5, confirmed: true) }
        XCTAssertEqual(RecurringSpeaker.assess(cur, earlier: many, through: 22), .corroborated(total: 8, confirmed: 7))
    }
}

extension RecurringSpeakerTests {
    private struct Fixture {
        let first = TranscriptLine(start: 0, end: 3, speaker: "A", text: "The materials arrived.")
        let second = TranscriptLine(start: 4, end: 7, speaker: "A", text: "We unpacked the supplies.")
        private let pulses = [1,0,1,1,0,0,0,1,0,1, 0,1,0,0,1,1,0,0,0,1, 0,0,1,0,0,1,1,1,0,0]
        let box = CGRect(x: 0.1, y: 0.2, width: 0.22, height: 0.25)

        func frame(_ i: Int, epoch: UInt64 = 7, hide: Bool = false, collision: Bool = false,
                   tie: Bool = false, jump: Bool = false) -> AnalysisFrame {
            let pulse = (0..<30).contains(i % 40) && pulses[i % 40] == 1
            func face(_ id: Int, _ rect: CGRect, _ active: Bool) -> FaceSample {
                FaceSample(id: id, box: rect, points: [.zero], quality: 0.9,
                    brow: nil, eye: nil, mouth: nil, dynamics: FaceDynamics(lipGap: active && pulse ? 8 : 0.3))
            }
            var faces = [face(2, collision ? box : box.offsetBy(dx: 0.55, dy: 0), tie)]
            if !hide { faces.append(face(1, jump ? box.offsetBy(dx: 0.28, dy: 0) : box, true)) }
            return AnalysisFrame(time: (Double(i) + 0.5) / 10, faces: faces, sourceEpoch: epoch)
        }

        var frames: [AnalysisFrame] { (0...70).map { frame($0) } }

        func trace(_ source: VoicePoint.Source) -> VoiceTrace {
            var trace = VoiceTrace()
            for i in 0..<70 {
                let active = i % 40 < 30 && pulses[i % 40] == 1
                trace.append([VoicePoint(time: Double(i + 1) / 10, pitchHz: active ? 170 : nil,
                    levelDB: active ? -18 : -57, source: source)])
            }
            return trace
        }

        func assessment(_ input: [AnalysisFrame]? = nil, extra: [TranscriptLine] = [],
                        links: [TurnLink] = [], track: Int = 2) -> RecurringSpeaker.Assessment? {
            RecurringSpeaker.matches(lines: [first, second] + extra, links: links,
                frames: (input ?? frames).map(MouthSynchronization.Snapshot.init),
                audio: trace(.file(track: 2)), source: .file(track: track), epoch: 7, through: 7.05)[SalesAnchor(second)]?.assessment
        }
    }

    func testIndependentTimingAndReviewedLinkRequireExactEvidence() {
        let f = Fixture()
        XCTAssertEqual(f.assessment(), .corroborated(total: 2, confirmed: 0))
        let prior = TurnLink(anchor: SalesAnchor(f.first), track: 1, sampleTime: f.frames[4].time, box: f.box)
        XCTAssertEqual(f.assessment(links: [prior]), .corroborated(total: 2, confirmed: 1))
        let stale = TurnLink(anchor: SalesAnchor(f.first), track: 1, sampleTime: f.frames[4].time,
                             box: f.box.offsetBy(dx: 0.28, dy: 0))
        XCTAssertEqual(f.assessment(links: [stale]), .single)
        XCTAssertEqual(f.assessment(links: [prior, prior]), .single)
        XCTAssertNil(f.assessment(track: 1))
        XCTAssertNil(f.assessment(extra: [f.second]))
        XCTAssertNil(f.assessment(extra: [.init(start: 6.7, end: 7, speaker: "B", text: "Interruption")]))
        XCTAssertNil(f.assessment((0...70).map { f.frame($0, tie: $0 >= 40) }))
    }

    func testConflictingNewerTurnAlsoRetiresAnOlderTimingHint() {
        let f = Fixture()
        let other = TranscriptLine(start: 4, end: 7, speaker: "B", text: "Different caption label.")
        let result = RecurringSpeaker.matches(lines: [f.first, other], links: [],
            frames: f.frames.map(MouthSynchronization.Snapshot.init), audio: f.trace(.file(track: 2)),
            source: .file(track: 2), epoch: 7, through: 7.05)
        XCTAssertTrue(result.isEmpty)
    }

    func testOcclusionsReusedIDsAndTrackJumpsStopCorroboration() {
        let f = Fixture()
        for frame in [f.frame(36, hide: true), f.frame(36, jump: true), f.frame(36, collision: true),
                      f.frame(36, epoch: 6)] {
            var input = f.frames
            input[36] = frame
            XCTAssertEqual(f.assessment(input), .single)
        }
        var input = f.frames
        input[43] = f.frame(43, collision: true)
        XCTAssertNil(f.assessment(input))
        input = f.frames
        input[70] = f.frame(70, hide: true)
        XCTAssertNil(f.assessment(input))
    }

    func testRecordedSeekRebuildsOnlyPriorSamplesAndStopsAtCut() {
        let f = Fixture()
        let store = RecordedFrameStore(pageSize: 8, cacheLimit: 4)
        defer { store.close() }
        store.append(f.frames, cuts: [f.frames[35].time])
        let snapshots = RecurringSpeaker.samples(in: store, through: 7.05)
        XCTAssertEqual(snapshots.first?.time, f.frames[35].time)
        let before = RecurringSpeaker.samples(in: store, through: 2.3)
        XCTAssertEqual(before.last?.time, f.frames[22].time)
        let match = RecurringSpeaker.matches(lines: [f.first, f.second], links: [], frames: snapshots,
            audio: f.trace(.file(track: 2)), source: .file(track: 2), epoch: 7, through: 7.05)
        XCTAssertEqual(match[SalesAnchor(f.second)]?.assessment, .single)
    }

    @MainActor
    func testUnnamedLiveTurnsShowRepeatTimingWithoutSavingOrRestoringAfterOcclusion() async throws {
        let f = Fixture()
        let s = Session(readHistory: false)
        defer { s.stopLive(); s.shutdown() }
        s.appAudio = true
        s.transcribeApp = true
        s.beginLiveReview(title: "Timing fixture")
        s.voice = f.trace(.application)
        func offer(_ frame: AnalysisFrame) {
            let packet = Analyzer.Packet(frame: frame, events: [], suggestion: nil, costMS: 1)
            s.receive(.init(packet: packet, aspect: 1, preview: .hold, events: []))
        }
        for frame in f.frames { offer(frame) }
        s.appendLiveTranscript([f.first, f.second])
        await s.settleTake()
        await s.reactionFeed.settle(s)
        let cue = try XCTUnwrap(s.reactionFeed.visible(s, frame: s.currentFrame)[1])
        XCTAssertEqual(cue.origin, .sync)
        XCTAssertTrue(cue.label.hasPrefix("Speaker? · 2 turns"))
        XCTAssertTrue(s.lines.allSatisfy(\.speaker.isEmpty))
        XCTAssertTrue(s.reactionEvents.isEmpty)
        XCTAssertTrue(s.speakerLinks.isEmpty)
        offer(f.frame(71, hide: true))
        offer(f.frame(72))
        await s.reactionFeed.settle(s)
        XCTAssertNil(s.reactionFeed.visible(s, frame: s.currentFrame)[1])
    }
}
