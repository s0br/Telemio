import XCTest
@testable import Telemio

final class TurnTimingTests: XCTestCase {
    /// Half-open ranges in tenths of a second. Each point is stamped at the
    /// end of its observation, on its source's own 100 ms grid.
    private func trace(_ source: VoicePoint.Source, _ count: Int, _ speech: [Range<Int>],
                       offset: Double = 0, gain: Double = 0, hz: Double? = nil) -> [VoicePoint] {
        (0..<count).map { i in
            let active = speech.contains { $0.contains(i) }
            let pitch = (hz ?? (source == .microphone ? 130 : 190)) + Double((i * 7) % 11)
            return VoicePoint(time: Double(i + 1) / 10 + offset, pitchHz: active ? pitch : nil,
                              levelDB: active ? -24 + Double(i % 5) + gain : nil,
                              flags: active ? [] : .digitalSilence, source: source)
        }
    }

    func testAttemptsOnStaggeredClocksUseActualIntervalsAndExpire() throws {
        let mic = trace(.microphone, 120, [0..<120])
        let room = trace(.application, 120, [40..<50, 89..<100], offset: 0.04)
        let now = 10.05
        let report = TurnTiming.analyze(mic: mic, meeting: room, at: now)
        XCTAssertTrue(report.ready && report.micActive && report.meetingActive)
        XCTAssertTrue(report.yieldFloor)
        XCTAssertFalse(report.waiting)
        XCTAssertEqual(report.overlaps.count, 2)
        XCTAssertEqual(report.overlaps.first?.lowerBound ?? 0, 4.04, accuracy: 1e-6)
        XCTAssertEqual(report.overlaps.first?.upperBound ?? 0, 5.04, accuracy: 1e-6)
        XCTAssertEqual(report.overlaps.last?.lowerBound ?? 0, 8.94, accuracy: 1e-6)
        XCTAssertEqual(report.overlaps.last?.upperBound, 10)
        XCTAssertEqual(try XCTUnwrap(report.micShare), 9.96 / (9.96 + 2.06), accuracy: 1e-6)
        XCTAssertEqual(report, TurnTiming.analyze(mic: Array(mic.prefix(100)), meeting: Array(room.prefix(100)), at: now))
        XCTAssertFalse(TurnTiming.analyze(mic: mic, meeting: room, at: 9.5).yieldFloor)
        XCTAssertFalse(TurnTiming.analyze(mic: mic, meeting: room, at: 11).yieldFloor)
    }

    func testOneResponseBreathsAndShortConfirmationsDoNotRepeatTheCue() {
        let mine = trace(.microphone, 100, [0..<100])
        for speech in [[12..<16, 30..<35, 80..<85, 96..<100], [20..<100], [75..<86, 90..<100]] {
            let report = TurnTiming.analyze(mic: mine, meeting: trace(.application, 100, speech), at: 10)
            XCTAssertFalse(report.yieldFloor)
        }
        let response = trace(.application, 100, [30..<100])
        let breaths = trace(.microphone, 100, [0..<45, 50..<72, 80..<100])
        XCTAssertFalse(TurnTiming.analyze(mic: breaths, meeting: response, at: 10).yieldFloor)
        let short = trace(.application, 100, [20..<24, 50..<56, 95..<100])
        XCTAssertTrue(TurnTiming.analyze(mic: mine, meeting: short, at: 10).overlaps.isEmpty)
    }

    func testWaitCueNeedsSustainedLeadInRealPauseAndRecentRestart() {
        func analyze(first: Int = 50, restart: Int = 59, reply: [Range<Int>] = [], now: Double = 6.6) -> Bool {
            let mic = trace(.microphone, 90, [0..<first, restart..<90])
            return TurnTiming.analyze(mic: mic, meeting: trace(.application, 90, reply), at: now).waiting
        }
        XCTAssertTrue(analyze())
        XCTAssertFalse(analyze(now: 5.8))
        XCTAssertFalse(analyze(now: 8.5))
        XCTAssertFalse(analyze(first: 22, restart: 31, now: 3.8))
        XCTAssertFalse(analyze(restart: 54))
        XCTAssertFalse(analyze(restart: 71, now: 8))
        XCTAssertFalse(analyze(reply: [51..<58]))
        XCTAssertFalse(analyze(reply: [60..<72]))
    }

    func testIndependentInputsNeverAssumeAnAbsentStreamIsQuiet() {
        let mic = trace(.microphone, 80, [0..<54, 62..<80])
        let alone = TurnTiming.analyze(mic: mic, meeting: [], at: 7)
        XCTAssertTrue(alone.micActive)
        XCTAssertFalse(alone.ready || alone.waiting || alone.yieldFloor || alone.meetingActive)
        XCTAssertNil(alone.micShare)
        XCTAssertEqual(alone.monologue, 7, accuracy: 1e-6)
        let room = trace(.application, 80, [0..<80])
        let listening = TurnTiming.analyze(mic: [], meeting: room, at: 7)
        XCTAssertFalse(listening.ready || listening.micActive)
        XCTAssertTrue(listening.meetingActive)
        XCTAssertNil(listening.micShare)
        XCTAssertEqual(TurnTiming.analyze(mic: room, meeting: mic, at: 7), .init())
        XCTAssertEqual(TurnTiming.analyze(mic: mic, meeting: room, at: .nan), .init())
        XCTAssertEqual(TurnTiming.analyze(mic: mic, meeting: room, at: 9), .init())
    }

    func testShareUsesCommonCoverageAndRunsRestartAfterRealPauses() throws {
        let mic = trace(.microphone, 100, [0..<60, 85..<100])
        let room = trace(.application, 60, [20..<45], offset: 4)
        let report = TurnTiming.analyze(mic: mic, meeting: room, at: 10)
        XCTAssertTrue(report.overlaps.isEmpty)
        XCTAssertEqual(report.monologue, 1.5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(report.micShare), 3.5 / 6, accuracy: 1e-6)
        let silence = TurnTiming.analyze(mic: trace(.microphone, 50, []), meeting: trace(.application, 50, []), at: 5)
        XCTAssertNil(silence.micShare)
        XCTAssertFalse(silence.micActive || silence.meetingActive)
    }

    func testReplyDuringBreathEndsTheRunButQuietDoesNot() {
        let mic = trace(.microphone, 90, [0..<70, 78..<90])
        let pause = TurnTiming.analyze(mic: mic, meeting: trace(.application, 90, []), at: 9)
        let reply = TurnTiming.analyze(mic: mic, meeting: trace(.application, 90, [71..<77]), at: 9)
        XCTAssertEqual(pause.monologue, 9, accuracy: 1e-6)
        XCTAssertEqual(reply.monologue, 1.2, accuracy: 1e-6)
        XCTAssertFalse(reply.waiting || reply.yieldFloor)
    }

    func testRefinedEdgesAndShortUnvoicedConsonants() {
        let mic = trace(.microphone, 50, [0..<50])
        var room = trace(.application, 50, [10..<14, 16..<22])
        room[10].activeStart = 1.035
        room[21].activeEnd = 2.137
        for i in 14...15 {
            room[i] = VoicePoint(time: room[i].time, pitchHz: nil, levelDB: -28, source: .application)
        }
        let report = TurnTiming.analyze(mic: mic, meeting: room, at: 5)
        XCTAssertEqual(report.overlaps, [1.035..<2.137])
        XCTAssertFalse(report.yieldFloor)
    }

    func testGapsDamageAndIncoherentClocksBreakEvidence() {
        let mic = trace(.microphone, 70, [0..<50, 59..<70])
        let room = trace(.application, 70, [])
        for issue in 0..<7 {
            var broken = room
            switch issue {
            case 0: broken.remove(at: 54)
            case 1: broken[54].flags = .invalid
            case 2: broken[54].flags = .clipped
            case 3: broken[54] = broken[53]
            case 4: broken[54].source = .file(track: 0)
            case 5: broken[54] = VoicePoint(time: 5.5, pitchHz: nil, levelDB: nil, source: .application)
            default: broken[69] = VoicePoint(time: .nan, pitchHz: nil, levelDB: -5, source: .application)
            }
            let report = TurnTiming.analyze(mic: mic, meeting: broken, at: 7)
            XCTAssertFalse(report.ready || report.waiting || report.yieldFloor)
            XCTAssertNil(report.micShare)
        }
    }

    func testDelayedAttenuatedCopyAndInterleavedVoicingAreNotDoubleTalk() {
        let speech = [0..<30, 50..<100]
        let mic = trace(.microphone, 100, speech, offset: 0.18, gain: -13, hz: 190)
        let room = trace(.application, 102, speech)
        let echo = TurnTiming.analyze(mic: mic, meeting: room, at: 10.2)
        XCTAssertTrue(echo.overlaps.isEmpty)
        XCTAssertFalse(echo.yieldFloor || echo.waiting)
        XCTAssertNil(echo.micShare)
        let even = stride(from: 0, to: 100, by: 2).map { $0..<($0 + 1) }
        let odd = even.map { ($0.lowerBound + 1)..<($0.upperBound + 1) }
        let alternating = TurnTiming.analyze(mic: trace(.microphone, 100, even),
                                             meeting: trace(.application, 100, odd), at: 10)
        XCTAssertTrue(alternating.overlaps.isEmpty)
    }

    func testNoiseAndBlipsNeverEstablishSpeech() {
        let mic = trace(.microphone, 100, [0..<100])
        let noise = (1...100).map { i in
            VoicePoint(time: Double(i) / 10, pitchHz: i.isMultiple(of: 2) ? 180 : nil,
                       levelDB: i.isMultiple(of: 2) && i != 100 ? -53 : -20, source: .application)
        }
        let report = TurnTiming.analyze(mic: mic, meeting: noise, at: 10)
        XCTAssertFalse(report.meetingActive || report.yieldFloor || report.waiting)
        XCTAssertTrue(report.overlaps.isEmpty)
        XCTAssertEqual(report.micShare, 1)
    }

    func testPureToneWithPitchFromVoiceEngineDoesNotEstablishATurn() {
        let samples = (0..<48_000).map { Float(0.3 * sin(2 * .pi * 200 * Double($0) / 16_000)) }
        let tone = VoiceEngine(source: .application).push(samples, at: 0)
        XCTAssertEqual(tone.compactMap(\.usablePitch).count, 30)
        let report = TurnTiming.analyze(mic: trace(.microphone, 30, [0..<30]), meeting: tone, at: 3)
        XCTAssertFalse(report.meetingActive)
        XCTAssertTrue(report.overlaps.isEmpty)
        XCTAssertEqual(report.micShare, 1)
    }

    func testRollingBoundsExcludeOldAttemptsAndUnseenHistory() {
        let mic = trace(.microphone, 1350, [0..<1350])
        let room = trace(.application, 1350, [900..<910, 1190..<1220, 1340..<1350])
        let report = TurnTiming.analyze(mic: mic, meeting: room, at: 135)
        XCTAssertEqual(report.monologue, 120, accuracy: 1e-6)
        XCTAssertEqual(report.overlaps, [120..<122, 134..<135])
        XCTAssertFalse(report.yieldFloor)
    }
}
