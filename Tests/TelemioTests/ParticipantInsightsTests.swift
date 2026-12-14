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

    func testMotionAndVoiceProvideContextWithoutOverridingWording() throws {
        var input = linked([first], at: 10)
        input.movements = [movement(.headNod)]
        input.audio = pitchChange()
        let row = try XCTUnwrap(ParticipantInsights.build(input, frameAt: frame).moments.first { $0.source == .linked })
        XCTAssertEqual(row.title, "Stated · Concerned")
        XCTAssertTrue(try XCTUnwrap(row.context).contains("Possible nod"))
        XCTAssertTrue(row.details.contains { $0.contains("Mix pitch rose") })
        XCTAssertEqual(row.question, ConversationCoach.prompt(.concerned))
        input.reactions[0].evidence = .tentative
        let tentative = try XCTUnwrap(ParticipantInsights.build(input, frameAt: frame).moments.first { $0.source == .linked })
        XCTAssertEqual(tentative.title, "Possible · Concerned")
        XCTAssertFalse(try XCTUnwrap(tentative.context).contains("unresolved"))
        input.allowVisual = false
        input.allowVoice = false
        XCTAssertNil(ParticipantInsights.build(input, frameAt: frame).moments.first?.context)
    }

    func testRepeatsRequireTwoReviewedStatementsWithSameSpeakerAndTopic() {
        let later = TranscriptLine(start: 12, end: 15, speaker: first.speaker, text: "I am still concerned about the fees.")
        var input = linked([first, later], at: 15)
        input.reactions[1].label = .concerned
        func recent() -> ParticipantInsights.Moment? {
            ParticipantInsights.build(input, frameAt: frame).moments.first
        }
        XCTAssertEqual(recent()?.repeatedFrom, first.start)
        XCTAssertTrue(recent()?.question?.contains("missed") == true)
        input.reactions[1].topic = "security"
        XCTAssertNil(recent()?.repeatedFrom)
        input.reactions[1].topic = "pricing"
        input.reactions[0].decision = .suggested
        XCTAssertNil(recent()?.repeatedFrom)
        input.reactions[0].decision = .accepted
        input.reactions[0].resolved = true
        XCTAssertNil(recent()?.repeatedFrom)
        input.reactions[0].resolved = false
        input.lines.append(.init(start: 12.5, end: 14, speaker: "Other", text: "Can you repeat that?"))
        XCTAssertNil(recent()?.repeatedFrom)
    }

    func testPaceUsesOnlyCompletedExactLinksAndRejectsPlaceholderVoices() {
        var lines = [TranscriptLine]()
        for n in 0..<4 {
            let start = Double(n * 4)
            let words = n == 3 ? "Could we test this workflow across all of our warehouses?" : "We need to validate the workflow."
            lines.append(.init(start: start, end: start + 3, speaker: "Lo", text: words))
        }
        var input = linked(lines, at: 15)
        XCTAssertEqual(ParticipantInsights.build(input, frameAt: frame).moments.first?.paceFrom, 8)
        XCTAssertNil(ParticipantInsights.build(linked(lines, at: 14.9), frameAt: frame).moments.first?.paceChange)
        input.links.removeFirst()
        XCTAssertNil(ParticipantInsights.build(input, frameAt: frame).moments.first?.paceChange)
        let unknowns = lines.map { TranscriptLine(start: $0.start, end: $0.end, speaker: "Unknown", text: $0.text) }
        XCTAssertNil(ParticipantInsights.build(linked(unknowns, at: 15), frameAt: frame).moments.first?.paceChange)
    }

    func testPupilProxyAndSustainedOpeningNeedMatchingPeakAndNeverClassifyAYawn() throws {
        let prolonged = MotionEvent(track: 3, start: 2, end: 3.2, label: "Opening", change: 105, peakTime: 2.7,
                                    category: .sustainedOpening, sourceEpoch: 42)
        let short = MotionEvent(track: 3, start: 2.6, end: 2.9, label: "Opening", change: 105, peakTime: 2.7,
                               category: .sustainedOpening, sourceEpoch: 42)
        let left = MotionEvent(track: 3, start: 2, end: 3, label: "Pupil", change: -14, peakTime: 2.7,
                               category: .pupilShift, sourceEpoch: 42)
        var input = ParticipantInsights.Input(pin: pin, through: 4, live: false, movements: [prolonged, short, left])
        func build(quality: Double = 0.8, shift: Double = -14, peak: Double = 2.7) -> [ParticipantInsights.Moment] {
            var face = FaceSample(id: 3, box: box, points: [CGPoint(x: 0.2, y: 0.3)], quality: quality,
                                  brow: nil, eye: nil, mouth: 105)
            face.dynamics = FaceDynamics(pupilShift: shift)
            return ParticipantInsights.build(input) { _ in
                AnalysisFrame(time: peak, faces: [face], sourceEpoch: 42)
            }.moments
        }
        XCTAssertEqual(build().map(\.title), ["Mouth held open", "Pupils shifted left in frame"])
        XCTAssertEqual(build(shift: 14).map(\.title), ["Mouth held open"])
        XCTAssertTrue(build(quality: 0.3).isEmpty)
        XCTAssertTrue(build(peak: 2.69).isEmpty)
        XCTAssertTrue(build().allSatisfy { $0.question == nil && $0.context == nil })
        input = .init(pin: pin, through: 2.99, live: false, movements: [prolonged, short, left])
        XCTAssertTrue(build().isEmpty)
    }

    func testRhythmIsCurrentStableAndScopedToSelectedPose() throws {
        var input = ParticipantInsights.Input(pin: pin, through: 30, live: true)
        let pose = try XCTUnwrap(PostureSample(time: 30, track: 3,
            joints: [.leftShoulder: CGPoint(x: 0.08, y: 0.6), .rightShoulder: CGPoint(x: 0.4, y: 0.58)],
            size: CGSize(width: 640, height: 480)))
        input.frame = .init(time: 30, faces: [sample()], poses: [pose], sourceEpoch: 42)
        input.shoulderRate = 15
        func read() -> String? { ParticipantInsights.build(input, frameAt: frame).shoulderRhythm }
        XCTAssertTrue(try XCTUnwrap(read()).contains("15 cycles/min"))
        input.shoulderRate = .nan
        XCTAssertNil(read())
        input.shoulderRate = 15
        let stale = ParticipantInsights.Input(pin: pin, through: 31, live: true, frame: input.frame, shoulderRate: 15)
        XCTAssertNil(ParticipantInsights.build(stale, frameAt: frame).shoulderRhythm)
        input.frame?.sourceEpoch = 44
        XCTAssertNil(read())
        input.frame?.sourceEpoch = 42
        input.allowVisual = false
        XCTAssertNil(read())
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

final class ParticipantPaceChangeTests: XCTestCase {
    typealias S = ParticipantInsights.PaceSample
    func testIncreaseFiltersNoiseAndDuplicates() {
        let cur = S(start: 180, end: 190, speaker: "Nadia", wpm: 186)
        let prev = [
            S(start: 145, end: 154, speaker: "Nadia", wpm: 124),
            S(start: 88, end: 96, speaker: "Nadia", wpm: 118),
            S(start: 118, end: 127, speaker: "Nadia", wpm: 120),
            S(start: 118, end: 127, speaker: "Nadia", wpm: 120),
            S(start: 156, end: 164, speaker: "Tomas", wpm: 210),
            S(start: 10, end: 20, speaker: "Nadia", wpm: 90),
            S(start: 176, end: 184, speaker: "Nadia", wpm: 115),
            S(start: 166, end: 167, speaker: "Nadia", wpm: 120)
        ]
        guard let res = ParticipantInsights.paceChange(current: cur, previous: prev) else { XCTFail(); return }
        XCTAssertEqual(res.from, 145)
        XCTAssertEqual(res.text, "Caption pace increased from about 120 to 186 wpm based on 3 prior turns")
    }
    func testDecreaseUsesMedianAndNearestPriorStart() {
        let cur = S(start: 210, end: 222, speaker: "Devon", wpm: 92)
        let prev = [
            S(start: 184, end: 195, speaker: "Devon", wpm: 146),
            S(start: 105, end: 115, speaker: "Devon", wpm: 154),
            S(start: 160, end: 170, speaker: "Devon", wpm: 152),
            S(start: 132, end: 141, speaker: "Devon", wpm: 148)
        ]
        guard let res = ParticipantInsights.paceChange(current: cur, previous: prev) else { XCTFail(); return }
        XCTAssertEqual(res.from, 184)
        XCTAssertEqual(res.text, "Caption pace decreased from about 150 to 92 wpm based on 4 prior turns")
    }
    func testSuppressesSmallChangeAndOverlaps() {
        let small = [S(start: 90, end: 98, speaker: "Keiko", wpm: 120),
            S(start: 105, end: 112, speaker: "Keiko", wpm: 118),
            S(start: 120, end: 128, speaker: "Keiko", wpm: 122)]
        XCTAssertNil(ParticipantInsights.paceChange(current: S(start: 140, end: 148, speaker: "Keiko", wpm: 138), previous: small))
        let overlap = [S(start: 90, end: 102, speaker: "Keiko", wpm: 120),
            S(start: 98, end: 110, speaker: "Keiko", wpm: 120),
            S(start: 116, end: 124, speaker: "Keiko", wpm: 120),
            S(start: 126, end: 134, speaker: "Keiko", wpm: 120)]
        XCTAssertNil(ParticipantInsights.paceChange(current: S(start: 140, end: 148, speaker: "Keiko", wpm: 190), previous: overlap))
    }
    func testSuppressesInconsistentBaselineAndBlankSpeaker() {
        let noisy = [S(start: 80, end: 90, speaker: "Mateo", wpm: 72),
            S(start: 105, end: 115, speaker: "Mateo", wpm: 124),
            S(start: 130, end: 140, speaker: "Mateo", wpm: 196)]
        XCTAssertNil(ParticipantInsights.paceChange(current: S(start: 160, end: 170, speaker: "Mateo", wpm: 210), previous: noisy))
        let blank = [S(start: 80, end: 90, speaker: " ", wpm: 110),
            S(start: 100, end: 110, speaker: " ", wpm: 112),
            S(start: 120, end: 130, speaker: " ", wpm: 108)]
        XCTAssertNil(ParticipantInsights.paceChange(current: S(start: 140, end: 150, speaker: " ", wpm: 180), previous: blank))
    }
}
