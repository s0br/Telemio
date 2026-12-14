import XCTest
@testable import Telemio

final class LiveTranscriberTests: XCTestCase {
    func testStopWarnsOnlyForUnfinishedAppAudioDuringRecognition() {
        let app = AudioPacketGate()
        let mic = AudioPacketGate()
        XCTAssertTrue(mic.admit())
        func snapshot() -> LiveMetrics.Capture {
            .init(input: 0, busyDrops: 0, delivery: CaptureTiming().snapshot(at: 1),
                  appAudioPackets: app.snapshot(), microphonePackets: mic.snapshot())
        }
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: true, capture: snapshot()), "")
        XCTAssertTrue(app.admit())
        let frozen = snapshot()
        app.finish(delivered: false)
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: false, capture: frozen), "")
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: true, capture: snapshot()), "")
        let warning = Session.liveStopMessage(reason: nil, recognizing: true, capture: frozen)
        XCTAssertTrue(warning.contains("missing final words"))
        let interrupted = Session.liveStopMessage(reason: "Access revoked.", recognizing: true, capture: frozen)
        XCTAssertTrue(interrupted.contains("Access revoked."))
        XCTAssertTrue(interrupted.contains(warning))
        XCTAssertEqual(Session.liveStopMessage(reason: nil, recognizing: true, capture: nil), "")
        mic.finish(delivered: false)
    }

    func testOptInRequestNeverAllowsNetworkRecognition() {
        let request = LiveTranscriber.localRequest()
        XCTAssertTrue(request.requiresOnDeviceRecognition)
        XCTAssertTrue(request.shouldReportPartialResults)
    }

    func testRejectsInvalidAppAudio() {
        XCTAssertNil(LiveTranscriber.Packet([], at: 0))
        XCTAssertNil(LiveTranscriber.Packet([.nan], at: 1))
        XCTAssertNil(LiveTranscriber.Packet([0.1], at: -.infinity))
        XCTAssertNil(LiveTranscriber.Packet([0.1], at: -0.1))
        XCTAssertNil(LiveTranscriber.Packet(Array(repeating: 1, count: 16_001), at: 0))
    }

    func testGapStartsNewRecognitionClockWithoutFillingInMissingAudio() throws {
        var window = LiveTranscriber.Window()
        let silence = try XCTUnwrap(LiveTranscriber.Packet([0, 0], at: 2))
        XCTAssertFalse(window.accept(silence))
        let first = try XCTUnwrap(LiveTranscriber.Packet(Array(repeating: 0.1, count: 8000), at: 12.125))
        XCTAssertTrue(window.accept(first))
        XCTAssertEqual(window.start, 12.125)
        XCTAssertEqual(window.duration, 0.5)
        XCTAssertFalse(window.needsRestart(try XCTUnwrap(.init([0.1], at: 12.625))))
        XCTAssertTrue(window.needsRestart(try XCTUnwrap(.init([0.1], at: 12.25))))
        XCTAssertTrue(window.needsRestart(try XCTUnwrap(.init([0.1], at: 13))))
    }

    func testQuietBoundaryAndContinuousInputLimit() throws {
        var window = LiveTranscriber.Window()
        XCTAssertTrue(window.accept(try XCTUnwrap(.init(Array(repeating: 0.4, count: 8000), at: 0))))
        XCTAssertFalse(window.ready)
        XCTAssertTrue(window.accept(try XCTUnwrap(.init(Array(repeating: 0, count: 8000), at: 0.5))))
        XCTAssertTrue(window.ready)
        // Accuracy preserves the previous maximum continuous speech window.
        var continuous = LiveTranscriber.Window(mode: .accuracy)
        for second in 0..<14 {
            XCTAssertFalse(continuous.ready)
            XCTAssertTrue(continuous.accept(try XCTUnwrap(.init(Array(repeating: 0.05, count: 16_000), at: Double(second)))))
        }
        XCTAssertTrue(continuous.ready)
        XCTAssertEqual(continuous.duration, 14)
    }

    private func feed(_ value: Float, samples: Int, into window: inout LiveTranscriber.Window) throws {
        let input = try XCTUnwrap(LiveTranscriber.Packet(Array(repeating: value, count: samples),
                                                       at: window.start + window.duration))
        XCTAssertTrue(window.accept(input))
    }

    func testModesPreferAnEarlierQuietBreakWithTheSameInput() throws {
        for mode in LiveTranscriber.Mode.allCases {
            var window = LiveTranscriber.Window(mode: mode)
            try feed(0.16, samples: 16_000, into: &window)
            // Pauses between syllables must not submit a half-spoken word.
            try feed(0, samples: 1_280, into: &window)
            XCTAssertFalse(window.ready)
            try feed(0.04, samples: 3_200, into: &window)
            try feed(0, samples: 4_800, into: &window)
            XCTAssertEqual(window.ready, mode == .fast)
            if !window.ready {
                try feed(0, samples: 2_400, into: &window)
                XCTAssertEqual(window.ready, mode == .balanced)
            }
            if !window.ready {
                try feed(0, samples: 800, into: &window)
                XCTAssertTrue(window.ready)
            }
        }
    }

    func testBoundedContinuousInputUsesAllSamplesAcrossTheHandoff() throws {
        for (mode, seconds) in [(LiveTranscriber.Mode.fast, 5), (.balanced, 8), (.accuracy, 14)] {
            var window = LiveTranscriber.Window(mode: mode)
            for _ in 0..<(seconds - 1) {
                try feed(0.1, samples: 16_000, into: &window)
            }
            try feed(0.1, samples: 15_899, into: &window)
            XCTAssertFalse(window.ready)
            let samples = (1...333).map { Float($0) / 1_000 }
            let input = try XCTUnwrap(LiveTranscriber.Packet(samples, at: window.duration))
            let (prefix, tail) = window.partition(input)
            XCTAssertEqual(prefix.samples.count, 101)
            XCTAssertTrue(window.accept(prefix))
            XCTAssertTrue(window.ready)
            XCTAssertEqual(window.duration, Double(seconds))
            let rest = try XCTUnwrap(tail)
            XCTAssertEqual(prefix.samples + rest.samples, samples)
            var next = LiveTranscriber.Window(mode: mode)
            XCTAssertTrue(next.accept(rest))
            XCTAssertEqual(next.start, Double(seconds), accuracy: 1e-9)
            XCTAssertEqual(next.duration, Double(232) / 16_000, accuracy: 1e-9)
            XCTAssertFalse(next.ready)
        }
    }

    func testLowVolumeHoldAndHardCapEvenWithoutDetectedSpeech() {
        var fast = LiveTranscriber.Endpoint(mode: .fast)
        fast.append(Array(repeating: 0.001, count: 16_000))
        fast.append(Array(repeating: 0, count: 4_800))
        XCTAssertFalse(fast.ready)
        fast.append(Array(repeating: 0, count: 3_200))
        XCTAssertTrue(fast.ready)

        for mode in LiveTranscriber.Mode.allCases {
            var quiet = LiveTranscriber.Endpoint(mode: mode)
            quiet.append(Array(repeating: 0.00001, count: quiet.limit - 1))
            XCTAssertFalse(quiet.ready)
            quiet.append([0.00001])
            XCTAssertTrue(quiet.ready)
        }
    }

    func testQuietBreakAcrossArbitraryPacketWidthsAndPriorClicks() {
        var clicks = LiveTranscriber.Endpoint(mode: .fast)
        for _ in 0..<4 {
            clicks.append(Array(repeating: 0.07, count: 640))
            clicks.append(Array(repeating: 0, count: 6_400))
        }
        XCTAssertFalse(clicks.ready)

        let signal = Array(repeating: Float(0.08), count: 16_000) + Array(repeating: 0, count: 6_400)
        for width in [137, 320, 521, 1_024, 8_192] {
            var test = LiveTranscriber.Endpoint()
            let prefix = signal.dropLast()
            for start in stride(from: 0, to: prefix.count, by: width) {
                test.append(Array(prefix[start..<min(start + width, prefix.count)]))
            }
            XCTAssertFalse(test.ready)
            test.append([0])
            XCTAssertTrue(test.ready)
            XCTAssertEqual(test.frames, signal.count)
        }
    }

    func testPauseInsidePacketNeverChopsAResumedUtterance() {
        var fast = LiveTranscriber.Endpoint(mode: .fast)
        fast.append(Array(repeating: 0.08, count: 16_000))
        fast.append(Array(repeating: 0, count: 4_800) + [0.18])
        XCTAssertFalse(fast.ready)
        XCTAssertEqual(fast.frames, 20_801)
        fast.append(Array(repeating: 0.08, count: 319))
        XCTAssertFalse(fast.ready)
    }

    func testPreferBriefPauseNearContinuousLimit() {
        for (mode, voicedWindows, quietWindows) in [(LiveTranscriber.Mode.fast, 160, 6), (.balanced, 270, 8)] {
            var test = LiveTranscriber.Endpoint(mode: mode)
            test.append(Array(repeating: 0.08, count: voicedWindows * 320))
            XCTAssertFalse(test.ready)
            test.append(Array(repeating: 0, count: quietWindows * 320))
            XCTAssertTrue(test.ready)
            XCTAssertLessThan(test.frames, test.limit)
        }
        var accuracy = LiveTranscriber.Endpoint(mode: .accuracy)
        accuracy.append(Array(repeating: 0.08, count: 13 * 16_000))
        accuracy.append(Array(repeating: 0, count: 7_999))
        XCTAssertFalse(accuracy.ready)
        accuracy.append([0])
        XCTAssertTrue(accuracy.ready)
    }

    func testIdleClockUsesHostTimeSinceLastPacketOnly() {
        let fast = LiveTranscriber.Window(mode: .fast)
        let balanced = LiveTranscriber.Window()
        let accuracy = LiveTranscriber.Window(mode: .accuracy)
        XCTAssertLessThan(fast.idleSeconds, balanced.idleSeconds)
        XCTAssertLessThan(balanced.idleSeconds, accuracy.idleSeconds)
        XCTAssertEqual(fast.idleRemaining(last: 2_000_000_000, now: 2_020_000_000),
                       fast.idleSeconds - 0.02, accuracy: 1e-9)
        XCTAssertEqual(fast.idleRemaining(last: 1, now: 2_000_000_001), 0)
        XCTAssertEqual(fast.idleRemaining(last: 250, now: 249), fast.idleSeconds)
    }

    func testMetricsDistinguishAudioBacklogAndRecognizerDelay() {
        var measurements = LiveTranscriber.Metrics(mode: .balanced)
        XCTAssertNil(measurements.lastFinalizeMS)
        measurements.record(audioSeconds: 2.5, turns: 2, backlogFrames: 2_400,
                            closed: 4_000_000_000, completed: 4_300_000_000)
        XCTAssertEqual(measurements.completedWindows, 1)
        XCTAssertEqual(measurements.finalTurns, 2)
        XCTAssertEqual(measurements.lastAudioSeconds, 2.5)
        XCTAssertEqual(measurements.lastBacklogSeconds, 0.15, accuracy: 1e-9)
        XCTAssertEqual(measurements.lastFinalizeMS, 300)
        measurements.record(audioSeconds: 0.75, turns: 0, backlogFrames: 0, closed: nil, completed: 12)
        XCTAssertEqual(measurements.completedWindows, 2)
        XCTAssertEqual(measurements.finalTurns, 2)
        XCTAssertNil(measurements.lastFinalizeMS)
    }

    @MainActor
    func testCancellationPrecedesPermissionPrompt() async throws {
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await LiveTranscriber.start(onLines: { _ in XCTFail() }, onError: { _ in XCTFail() })
                XCTFail("Should not request permission")
            } catch is CancellationError {}
        }.value
    }
}
