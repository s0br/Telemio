import XCTest
@testable import Telemio

final class ParticipantInsightsTests: XCTestCase {
    private let box = CGRect(x: 0.1, y: 0.2, width: 0.25, height: 0.24)
    private let pin = TrackPin(id: 3, epoch: 42)
    private let first = TranscriptLine(start: 6, end: 9, speaker: "Lin",
                                       text: "I am concerned about the pricing.")
    private let second = TranscriptLine(start: 13, end: 17, speaker: "Lin",
                                        text: "I am now confident about pricing.")

    private func sample(_ id: Int = 3, quality: Double = 0.85) -> FaceSample {
        FaceSample(id: id, box: box, points: [CGPoint(x: 0.2, y: 0.24)], quality: quality,
                   brow: -12, eye: 1, mouth: nil)
    }

    private func frame(_ time: Double) -> AnalysisFrame {
        AnalysisFrame(time: time, faces: [sample()], sourceEpoch: 42)
    }

    private func linked(_ lines: [TranscriptLine], at now: Double) -> ParticipantInsights.Input {
        let links = lines.map {
            TurnLink(anchor: SalesAnchor($0), track: 3, sampleTime: $0.end - 0.25, box: box)
        }
        let reactions = links.map { link in
            ReactionEvent(id: "turn-\(link.sampleTime)", start: link.anchor.start, end: link.anchor.end,
                          label: link.anchor.start == 6 ? .concerned : .confident,
                          topic: "pricing", evidence: .expressed, anchor: link.anchor,
                          decision: .accepted, track: 3, sampleTime: link.sampleTime, box: box)
        }
        return .init(pin: pin, through: now, live: false, lines: lines, links: links, reactions: reactions)
    }

    private func movement(_ category: MotionEvent.Category, track: Int = 3, epoch: UInt64 = 42,
                          confirmation: Double = 8) -> MotionEvent {
        MotionEvent(track: track, start: 7, end: 8, label: "Movement", change: 20, category: category,
                    sourceEpoch: epoch, confirmation: confirmation)
    }

    private func pitchChange(_ source: VoicePoint.Source = .file(track: 0)) -> VoiceTrace {
        var result = VoiceTrace()
        result.append((31...90).map { tick in
            VoicePoint(time: Double(tick) / 10, pitchHz: tick <= 60 ? 140 : 210, levelDB: -21, source: source)
        })
        return result
    }

    func testReviewedChangeKeepsBothReplayTargetsAndNeverReadsAhead() throws {
        let early = ParticipantInsights.build(linked([first, second], at: 16.9), frameAt: frame)
        XCTAssertEqual(early.linked, 1)
        XCTAssertNil(early.turningPoint)
        XCTAssertEqual(early.moments.first?.quote, first.text)
        XCTAssertEqual(early.topics, ["pricing"])

        let late = ParticipantInsights.build(linked([first, second], at: 17), frameAt: frame)
        let point = try XCTUnwrap(late.turningPoint)
        XCTAssertEqual(point.transition, "Concerned → Confident")
        XCTAssertEqual(point.from, first.start)
        XCTAssertEqual(point.start, second.start)
        XCTAssertNotNil(point.question)
        XCTAssertFalse(point.isAvailable(at: 16.999, live: false))
    }

    func testNoTransitionForUnconfirmedOrDifferentSpeakerOrTopic() {
        var draft = linked([first, second], at: 19)
        draft.reactions[1].decision = .suggested
        XCTAssertNil(ParticipantInsights.build(draft, frameAt: frame).turningPoint)
        draft.reactions[1].decision = .accepted
        draft.reactions[1].evidence = .tentative
        XCTAssertNil(ParticipantInsights.build(draft, frameAt: frame).turningPoint)
        draft.reactions[1].evidence = .expressed
        draft.reactions[1].topic = "delivery"
        XCTAssertNil(ParticipantInsights.build(draft, frameAt: frame).turningPoint)
        let other = TranscriptLine(start: 14, end: 17, speaker: "Another", text: second.text)
        XCTAssertNil(ParticipantInsights.build(linked([first, other], at: 19), frameAt: frame).turningPoint)
    }

    func testReusedTrackWrongFrameAndOverlappingFacesCannotInheritWords() {
        let input = linked([first], at: 10)
        for stale in [
            AnalysisFrame(time: 8.75, faces: [sample(4)], sourceEpoch: 42),
            AnalysisFrame(time: 8.75, faces: [sample()], sourceEpoch: 43),
            AnalysisFrame(time: 8.75, faces: [sample(), sample(4)], sourceEpoch: 42),
            AnalysisFrame(time: 8.75, faces: [sample(), sample()], sourceEpoch: 42),
            AnalysisFrame(time: 8.74, faces: [sample()], sourceEpoch: 42)
        ] {
            XCTAssertTrue(ParticipantInsights.build(input) { _ in stale }.moments.isEmpty)
        }
        XCTAssertTrue(ParticipantInsights.build(input) { _ in nil }.moments.isEmpty)
    }

    func testEditedAndDuplicateAnchorsAndUnlinkedTurnsAreExcluded() {
        var input = linked([first], at: 10)
        input.lines = [TranscriptLine(start: 6, end: 9, speaker: "Lin", text: "Different words")]
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
        input.lines = [first, first]
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
        input.lines = [first]
        input.links.append(TurnLink(anchor: SalesAnchor(first), track: 4, sampleTime: 8, box: box))
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
        input.links = []
        input.audio = pitchChange()
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
    }

    func testGracePeriodLinkCannotSupplyEarlierFacialData() throws {
        var input = linked([first], at: 9.1)
        input.links = [TurnLink(anchor: SalesAnchor(first), track: 3, sampleTime: 9.2, box: box)]
        input.reactions = []
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
        let later = ParticipantInsights.Input(pin: pin, through: 10, live: false, lines: input.lines,
                                               links: input.links)
        let row = try XCTUnwrap(ParticipantInsights.build(later, frameAt: frame).moments.first)
        XCTAssertFalse(row.details.contains { $0.contains("baseline") })
        XCTAssertFalse(row.isAvailable(at: 9.19, live: false))
        XCTAssertEqual(row.quote, first.text)
    }

    func testMovementMixAndPaceAreIndependentAndRespectContextSettings() throws {
        var input = linked([first], at: 10)
        input.movements = [movement(.lean), movement(.headNod), movement(.smileShape, track: 4),
                           movement(.headTurn, epoch: 99), movement(.headShake, confirmation: 11)]
        input.audio = pitchChange()
        let summary = ParticipantInsights.build(input, frameAt: frame)
        XCTAssertEqual(summary.moments.filter { $0.source == .visible }.count, 2)
        let facts = try XCTUnwrap(summary.moments.first { $0.source == .linked }).details
        XCTAssertTrue(facts.contains { $0.contains("shoulder width") })
        XCTAssertTrue(facts.contains { $0.contains("Possible nod") })
        XCTAssertTrue(facts.contains { $0.contains("Mix pitch rose") })
        XCTAssertTrue(facts.contains { $0.contains("120 words per minute") })
        XCTAssertTrue(facts.contains { $0.contains("-12% from personal baseline") })
        XCTAssertFalse(facts.contains { $0.contains("Lin") || $0.contains("agreed") })
        input.allowVisual = false
        input.allowVoice = false
        let limited = ParticipantInsights.build(input, frameAt: frame)
        XCTAssertEqual(limited.moments.count, 1)
        XCTAssertEqual(limited.moments.first?.details, ["Caption pace about 120 words per minute"])
    }

    func testMicrophoneAndLowQualitySamplesDoNotProduceMeasurements() {
        let facts = ParticipantInsights.evidence(for: first, track: 3, epoch: 42, movements: [],
            audio: pitchChange(.microphone), allowVoice: true, baseline: sample(quality: 0.2))
        XCTAssertEqual(facts, ["Caption pace about 120 words per minute"])
        let nearby = ParticipantInsights.evidence(for: first, track: 3, epoch: 42,
            movements: [movement(.lean, confirmation: 9.1)], audio: .init(), allowVoice: true, baseline: sample(4))
        XCTAssertEqual(nearby, facts)
    }

    func testPauseNeedsContinuousMeetingAudio() {
        let source = VoicePoint.Source.file(track: 0)
        let points = (21...90).map { tick -> VoicePoint in
            let t = Double(tick) / 10
            if (41...60).contains(tick) {
                return VoicePoint(time: t, pitchHz: nil, levelDB: nil, flags: .digitalSilence, source: source)
            }
            return VoicePoint(time: t, pitchHz: 140, levelDB: -21, source: source)
        }
        func hasPause(_ data: [VoicePoint]) -> Bool {
            var audio = VoiceTrace()
            audio.append(data)
            return ParticipantInsights.evidence(for: first, track: 3, epoch: 42, movements: [],
                    audio: audio, allowVoice: true, baseline: nil).contains { $0.contains("pause in meeting audio") }
        }
        XCTAssertTrue(hasPause(points))
        XCTAssertFalse(hasPause(points.filter { $0.time != 5.0 }))
    }

    func testTimingMatchExpiresOnSignalLossAndNeverBecomesAConfirmedLink() throws {
        var input = ParticipantInsights.Input(pin: pin, through: 10, live: true, lines: [first])
        input.reactions = [ReactionEvent(id: "guess", start: 6, end: 9, label: .concerned,
                                        topic: "pricing", evidence: .expressed, anchor: SalesAnchor(first))]
        input.possible = ParticipantCue(id: "r-guess", track: 3, epoch: 42, end: 9, available: 9, origin: .sync,
                                        title: "Stated · concerned", quote: first.text, details: [])
        input.frame = frame(9.99)
        let summary = ParticipantInsights.build(input, frameAt: frame)
        let row = try XCTUnwrap(summary.moments.first)
        XCTAssertEqual(row.source, .tentative)
        XCTAssertEqual(summary.linked, 0)
        XCTAssertTrue(summary.topics.isEmpty)
        XCTAssertFalse(row.isAvailable(at: 17, live: true))
        input.frame = frame(9.60)
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
        input.frame = AnalysisFrame(time: 10, faces: [sample(4)], sourceEpoch: 42)
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
        input.frame = AnalysisFrame(time: 10, faces: [sample(quality: 0.3)], sourceEpoch: 42)
        XCTAssertTrue(ParticipantInsights.build(input, frameAt: frame).moments.isEmpty)
    }

    func testLiveWindowAndReviewerNotesAreBoundToExactEvidence() {
        let note = ReactionEvent(id: "manual", start: 5, end: 6, label: .interested, topic: "demo",
                                 evidence: .reviewer, decision: .accepted, track: 3, sampleTime: 5.9, box: box)
        let input = ParticipantInsights.Input(pin: pin, through: 10, live: true, reactions: [note],
                                               movements: [movement(.shoulderSlope), movement(.brow)])
        let summary = ParticipantInsights.build(input, frameAt: frame)
        XCTAssertEqual(summary.moments.map(\.source), [.visible, .reviewer])
        XCTAssertEqual(ParticipantInsights.build(input) { _ in nil }.moments.map(\.source), [.visible])
        let stale = ParticipantInsights.Input(pin: pin, through: 41, live: true, reactions: [note],
                                               movements: input.movements)
        XCTAssertTrue(ParticipantInsights.build(stale, frameAt: frame).moments.isEmpty)
    }
}
