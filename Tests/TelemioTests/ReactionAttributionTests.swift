import XCTest
@testable import Telemio

final class ReactionAttributionTests: XCTestCase {
    private let line = TranscriptLine(start: 5, end: 8, speaker: "", text: "I'm interested in the pilot.")
    private let pulses = [1,0,1,1,0,0,0,1,0,1, 0,1,0,0,1,1,0,0,0,1, 0,0,1,0,0,1,1,1,0,0]

    private enum Scene {
        case normal, tie, duplicate, epochChange, duplicateTime, boxesOnly, still
    }

    // Each video sample sits inside the corresponding 100 ms audio bin. The
    // silent listener comes first so selection must actually use the envelope.
    private func frames(_ scene: Scene) -> [AnalysisFrame] {
        pulses.indices.map { i in
            func face(_ id: Int, moving: Bool) -> FaceSample {
                let gap = moving && pulses[i] == 1 ? 9.0 : 0.2
                return FaceSample(id: id, box: CGRect(x: id == 9 ? 0.6 : 0.1, y: 0.2, width: 0.2, height: 0.3),
                                  points: scene == .boxesOnly ? [] : [.zero], quality: 0.9,
                                  brow: nil, eye: nil, mouth: nil, dynamics: FaceDynamics(lipGap: gap))
            }
            let index = scene == .duplicateTime && i == 15 ? 14 : i
            var faces = [face(2, moving: scene == .tie), face(9, moving: scene != .still)]
            if scene == .duplicate && i == 15 { faces.append(faces[1]) }
            return AnalysisFrame(time: line.start + (Double(index) + 0.5) / 10, faces: faces,
                                 sourceEpoch: scene == .epochChange && i >= 15 ? 43 : 42)
        }
    }

    private func audio(_ source: VoicePoint.Source) -> [VoicePoint] {
        pulses.indices.map { i in
            let active = pulses[i] == 1
            return VoicePoint(time: line.start + Double(i + 1) / 10, pitchHz: active ? 170 : nil,
                              levelDB: active ? -20 : -58, source: source)
        }
    }

    private func match(_ scene: Scene = .normal, extra: [TranscriptLine] = [],
                       points: [VoicePoint]? = nil, epoch: UInt64 = 42) -> Int? {
        ReactionAttribution.suggestedTrack(for: line, lines: [line] + extra, frames: frames(scene),
                                           audio: points ?? audio(.application), epoch: epoch)
    }

    func testLiveAndRecordedAudioCanSuggestOneTrackForThisTurn() {
        XCTAssertEqual(match(), 9)
        let next = TranscriptLine(start: line.end, end: 9, speaker: "Kim", text: "Great.")
        XCTAssertEqual(match(extra: [next], points: audio(.file(track: 0))), 9)
    }

    func testCrosstalkDuplicateTurnAndCompetingMouthsAbstain() {
        let overlapping = TranscriptLine(start: 7.8, end: 9, speaker: "Kim", text: "Yes.")
        XCTAssertNil(match(extra: [overlapping]))
        XCTAssertNil(match(extra: [line]))
        XCTAssertNil(match(.tie))
    }

    func testBrokenContinuityOrMissingMeasurementsAbstain() {
        for scene in [Scene.duplicate, .epochChange, .duplicateTime, .boxesOnly, .still] {
            XCTAssertNil(match(scene), "\(scene)")
        }
        XCTAssertNil(match(epoch: 43))
        XCTAssertNil(match(points: []))
        var broken = audio(.application)
        broken.remove(at: 15)
        XCTAssertNil(match(points: broken))
    }
}

extension ReactionAttributionTests {
    @MainActor
    func testLateLiveFinalFindsSpeakerWithoutCreatingAnIdentity() async throws {
        let s = Session(readHistory:false)
        defer { s.stopLive(); s.shutdown() }
        s.appAudio = true
        s.transcribeApp = true
        s.beginLiveReview(title:"Controlled measurement sequence")
        s.voice.append(audio(.application),live:true)
        var sequence = frames(.normal)
        var last = try XCTUnwrap(sequence.last)
        for i in 0...26 {
            last = AnalysisFrame(time:8 + Double(i) / 10,faces:last.faces,sourceEpoch:42)
            sequence.append(last)
        }
        for f in sequence {
            let packet = Analyzer.Packet(frame:f,events:[],suggestion:nil,costMS:1)
            s.receive(.init(packet:packet,aspect:16/9,preview:.hold,events:[]))
        }
        XCTAssertGreaterThan(try XCTUnwrap(s.trace.first).time, line.start)
        XCTAssertTrue(s.reactionFeed.visible(s,frame:last).isEmpty)
        s.appendLiveTranscript([line])
        await s.reactionFeed.settle(s)
        let hints = s.reactionFeed.visible(s,frame:last)
        XCTAssertEqual(hints[9]?.origin,.sync)
        XCTAssertTrue(hints[9]?.label.contains("Speaker?") == true)
        XCTAssertEqual(hints[9]?.quote,line.text)
        XCTAssertNil(hints[2])
        XCTAssertNil(s.selected)
        XCTAssertTrue(s.speakerLinks.isEmpty)
        let reaction = try XCTUnwrap(s.reactionEvents.first)
        XCTAssertNil(reaction.track)
        XCTAssertEqual(reaction.decision,.suggested)
        XCTAssertEqual(s.lines.first?.speaker,"")
        s.reviewReaction(reaction,decision:.dismissed)
        await s.reactionFeed.settle(s)
        XCTAssertTrue(s.reactionFeed.visible(s,frame:last).isEmpty)
        s.undoReaction()
        await s.reactionFeed.settle(s)
        XCTAssertEqual(s.reactionFeed.visible(s,frame:last)[9]?.origin,.sync)
        s.options.suggestSpeakers = false
        await s.reactionFeed.settle(s)
        XCTAssertTrue(s.reactionFeed.visible(s,frame:last).isEmpty)
    }

    func testMissingCompetitorAndMicrophoneNeverCountAsMatches() {
        XCTAssertNil(match(points:audio(.microphone)))
        let partial = frames(.normal).map { f in
            var faces = f.faces
            faces[0].dynamics = nil
            return AnalysisFrame(time:f.time,faces:faces,sourceEpoch:f.sourceEpoch)
        }
        XCTAssertNil(ReactionAttribution.suggestedTrack(for:line,lines:[line],frames:partial,audio:audio(.application),epoch:42))
    }
}
