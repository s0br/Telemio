import XCTest
@testable import Telemio

final class ReactionContextTests: XCTestCase {
    private let line = TranscriptLine(start: 6, end: 9, speaker: "Priya", text: "I'm curious about pricing.")

    private func details(_ audio: [VoicePoint] = [], _ movements: [MotionEvent] = [],
                         track: Int? = nil, epoch: UInt64? = nil) -> [String] {
        ReactionContext.details(for: line, track: track, epoch: epoch, movements: movements, audio: audio)
            .map { $0.lowercased() }
    }

    // Each timestamp closes a 100 ms window. The first window after the caption starts ends at 6.1.
    private func voice(_ bins: ClosedRange<Int>, _ hz: Double = 140,
                       source: VoicePoint.Source = .file(track: 0)) -> [VoicePoint] {
        bins.map { VoicePoint(time: Double($0) / 10, pitchHz: hz, levelDB: -21, source: source) }
    }

    private var quiet: [VoicePoint] {
        (41...60).map {
            VoicePoint(time: Double($0) / 10, pitchHz: nil, levelDB: nil,
                       flags: .digitalSilence, source: .file(track: 0))
        }
    }

    func testPauseNeedsTwoAudibleBoundariesAndAnUnbrokenMix() {
        let before = voice(21...40), after = voice(61...90)
        let facts = details(before + quiet + after)
        XCTAssertTrue(facts.contains { $0.contains("pause") && $0.contains("2.0") })
        XCTAssertFalse(facts.contains { $0.contains("priya") || $0.contains("person") })

        var invalid = quiet
        invalid[10].flags = .invalid
        var gap = quiet
        gap.remove(at: 10)
        for interrupted in [quiet + after, before + quiet, before + invalid + after, before + gap + after,
                            before + quiet + voice(61...90, source: .application)] {
            XCTAssertFalse(details(interrupted).contains { $0.contains("pause") })
        }
    }

    func testPitchComparesSustainedVoicedWindowsFromOneMixOnly() {
        let before = voice(31...60, source: .application)
        let higher = voice(61...90, 210, source: .application)
        let facts = details(before + higher, track: 7, epoch: 3)
        XCTAssertTrue(facts.contains { $0.contains("pitch") && ($0.contains("higher") || $0.contains("rose")) })
        XCTAssertFalse(facts.contains { $0.contains("priya") || $0.contains("person") })

        var spike = voice(61...90, source: .application)
        spike[12] = higher[12]
        var clipped = higher
        for i in clipped.indices { clipped[i].flags = .clipped }
        for samples in [higher, before + spike, before + clipped, voice(31...60) + higher,
                        before + voice(61...90, source: .application) + voice(91...120, 210, source: .application)] {
            XCTAssertFalse(details(samples).contains { $0.contains("pitch") })
        }
    }

    func testVisibleChangesNeedTheRightPersonAndSceneWithinTheTurn() {
        for (label, word) in [("Head nod", "nod"), ("Head shake", "shake"), ("Lean forward", "lean")] {
            let event = MotionEvent(track: 7, start: 7, end: 7.5, label: label, change: 3, sourceEpoch: 3)
            XCTAssertTrue(details([], [event], track: 7, epoch: 3).contains { $0.contains(word) }, label)
            XCTAssertTrue(details([], [event], track: nil, epoch: 3).isEmpty)
            XCTAssertTrue(details([], [event], track: 7, epoch: nil).isEmpty)
            XCTAssertTrue(details([], [event], track: 8, epoch: 3).isEmpty)
            XCTAssertTrue(details([], [event], track: 7, epoch: 4).isEmpty)
        }
    }

    func testFutureOrInvalidEvidenceCannotRewriteACompletedReaction() {
        func nod(_ start: Double, _ end: Double, _ confirmation: Double, change: Double = 3) -> MotionEvent {
            MotionEvent(track: 7, start: start, end: end, label: "Head nod", change: change,
                        sourceEpoch: 3, confirmation: confirmation)
        }
        let rejected = [nod(7, 7.4, 9.1), nod(8.8, 9.2, 8.9), nod(1, 1.2, 1.2), nod(7, 7.4, 7.4, change: .nan)]
        XCTAssertTrue(details([], rejected, track: 7, epoch: 3).isEmpty)
        let audio = voice(21...40) + quiet + voice(61...90)
        let gestures = [nod(6.1, 6.3, 6.3), nod(7, 7.3, 7.3), nod(8, 8.4, 8.4)]
        let facts = details(audio, gestures, track: 7, epoch: 3)
        XCTAssertLessThanOrEqual(facts.count, 3)
        XCTAssertTrue(facts.contains { $0.contains("nod") })
        XCTAssertTrue(facts.contains { $0.contains("pause") })
        XCTAssertEqual(facts, details(audio + voice(91...120, 210), gestures + [nod(9.1, 9.4, 9.4)],
                                      track: 7, epoch: 3))
    }
}

extension ReactionContextTests {
    @MainActor
    func testReplayUsesTheOpeningAudioOfLongCaptions() async throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        let before = voice(1...50)
        let silence = Array(quiet.suffix(10))
        let opening = voice(61...100, 210)
        let tail = voice(101...360)
        let points = before + silence + opening + tail
        for duration in [3, 12, 18, 22, 30] {
            let turn = TranscriptLine(start: 6, end: 6 + Double(duration), speaker: "A", text: "I'm curious about pricing.")
            s.load(Recording(title: "Synthetic", url: URL(fileURLWithPath: "/fixture.vtt"), transcript: [turn]))
            s.duration = 40
            s.options.audioContext = true
            s.voice.append(points)
            let expected = ReactionContext.details(for: turn, track: nil, epoch: nil, movements: [], audio: points)
            XCTAssertEqual(expected.count, 2)
            let card = try XCTUnwrap(s.replayMoments.first { $0.kind == .wording })
            XCTAssertEqual(card.context, expected, "Caption duration \(duration)")
            s.options.audioContext = false
            XCTAssertEqual(s.replayMoments.first { $0.kind == .wording }?.context, [])
        }
    }
}
