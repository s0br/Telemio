#if DEBUG
import Foundation
import XCTest
@testable import Telemio

final class PlanD3Tests: XCTestCase {
    private let rect = CGRect(x: 10, y: 20, width: 500, height: 300)
    private let screen = CGRect(x: 0, y: 0, width: 1400, height: 960)

    func testClockOffsetMissingObservationsInterruptionAndDisplayMove() throws {
        var probe = HardwareMonitor()
        let start = probe.sample(elapsed: 1, capture: 1.75, window: rect, display: screen)
        XCTAssertEqual(start.clockSamples, 1)
        XCTAssertEqual(start.maximumClockDriftMS, 0)
        XCTAssertTrue(start.visible)
        let hidden = probe.sample(elapsed: 2, capture: nil, window: nil, display: nil)
        XCTAssertEqual(hidden.clockSamples, 1)
        XCTAssertEqual(hidden.hiddenSamples, 1)
        XCTAssertFalse(hidden.visible)
        let moved = probe.sample(elapsed: 3, capture: 3.75, window: rect.offsetBy(dx: 1400, dy: 0),
                                 display: screen.offsetBy(dx: 1400, dy: 0))
        XCTAssertEqual(moved.displayMoves, 1)
        XCTAssertEqual(moved.windowMoves, 1)
        XCTAssertEqual(moved.maximumClockDriftMS, 0)
        let drift = probe.sample(elapsed: 4, capture: 5.05, window: rect.insetBy(dx: 8, dy: 5), display: screen)
        XCTAssertEqual(drift.displayMoves, 2)
        XCTAssertEqual(drift.resizes, 1)
        XCTAssertEqual(drift.maximumClockDriftMS, 300, accuracy: 1e-6)
        let regression = probe.sample(elapsed: 6, capture: 4, window: rect, display: screen)
        XCTAssertEqual(regression.clockRegressions, 1)
        let payload = String(decoding: try JSONEncoder().encode(regression), as: UTF8.self)
        for key in ["width", "height", "origin", "frame", "stamp", "title", "path"] {
            XCTAssertFalse(payload.contains(key))
        }
    }

    private func points(_ index: Int, source: VoicePoint.Source, offset: Double = 0) -> [VoicePoint] {
        (1...10).map { i in
            let active = (3...5).contains(i)
            let hz: Double = source == .application ? 200 : 320
            let end = Double(index) + Double(i) / 10
            return VoicePoint(time: end, pitchHz: active ? hz : nil, levelDB: active ? -22 : nil,
                               flags: active ? [] : [.digitalSilence],
                               activeStart: active ? end - 0.1 + offset : nil, source: source)
        }
    }

    func testSeparateAudioCountersAndZeroAudioWithoutBackfill() throws {
        var probe = HardwareMonitor()
        var app = VoiceTrace(), mic = VoiceTrace()
        let missing = probe.sample(elapsed: 1, capture: 1, window: rect, display: screen, application: app)
        XCTAssertNil(missing.mic)
        XCTAssertEqual(missing.app?.windows, 0)
        app.append(points(1, source: .application))
        mic.append(points(1, source: .microphone))
        let first = probe.sample(elapsed: 2, capture: 2, window: rect, display: screen, application: app, microphone: mic)
        XCTAssertEqual(first.app?.tone200, 3)
        XCTAssertEqual(first.app?.tone320, 0)
        XCTAssertEqual(first.mic?.tone200, 0)
        XCTAssertEqual(first.mic?.tone320, 3)
        app.append(points(3, source: .microphone))
        let swapped = probe.sample(elapsed: 4, capture: 4, window: rect, display: screen, application: app, microphone: mic)
        XCTAssertEqual(swapped.mic?.windows, 10)
        XCTAssertEqual(swapped.app?.windows, 20)
        XCTAssertEqual(swapped.app?.wrongSource, 10)
        XCTAssertEqual(swapped.app?.gaps, 1)
    }

    func testFlashPairingAcrossReportsAndBoundedHistory() throws {
        var probe = HardwareMonitor()
        let flash = HardwareFlash()
        var app = VoiceTrace()
        flash.observe(lit: true, at: 0)
        flash.observe(lit: false, at: 0.1)
        flash.observe(lit: true, at: 0.2)
        flash.observe(lit: false, at: 0.2)
        XCTAssertEqual(flash.state(at: 0.2), true)
        XCTAssertNil(flash.state(at: 0.201))
        XCTAssertEqual(flash.recent().count, 1)
        let first = probe.sample(elapsed: 1, capture: 1, window: rect, display: screen, application: app, flash: flash)
        XCTAssertEqual(first.sync?.pairs, 0)
        app.append(points(0, source: .application, offset: 0.038))
        let later = probe.sample(elapsed: 2, capture: 2, window: rect, display: screen, application: app, flash: flash)
        XCTAssertEqual(later.sync?.pairs, 1)
        XCTAssertEqual(later.sync?.within150MS, 1)
        XCTAssertEqual(try XCTUnwrap(later.sync?.meanSignedMS), 38, accuracy: 0.001)
        for i in 1...100 {
            flash.observe(lit: false, at: Double(i) + 0.1)
            flash.observe(lit: true, at: Double(i) + 0.2)
            app.append(points(i, source: .application), live: true)
            _ = probe.sample(elapsed: Double(i + 2), capture: Double(i + 2), window: rect,
                             display: screen, application: app, flash: flash)
        }
        XCTAssertNil(flash.state(at: 0.2))
        XCTAssertEqual(flash.recent().edges.count, 24)
        let final = probe.sample(elapsed: 103, capture: 103, window: rect, display: screen, application: app, flash: flash)
        XCTAssertEqual(final.sync?.pairs, 101)
        XCTAssertEqual(final.sync?.flashes, 101)
        XCTAssertEqual(final.sync?.clicks, 101)
        XCTAssertEqual(final.sync?.absoluteMS?.count, 101)
    }

    @MainActor func testOneHourAcceleratedWithoutBackfillingOrStartingCapture() async throws {
        XCTAssertEqual(FixtureMetricsProbe.stimulus("Test — flash-click — Telemio QA Fixture"), "flash-click")
        XCTAssertNil(FixtureMetricsProbe.stimulus("Test — mic-tone — Telemio QA Fixture"))
        let probe = FixtureMetricsProbe(started: 10, stimulus: "flash-click")
        let empty = LiveMetrics(schemaVersion: 1, kind: "live", thermal: "nominal", elapsedSeconds: nil,
                                capture: nil, uiAnalysisCount: 0, analysisMS: nil, recentVideo: nil,
                                appAudio: nil, microphone: nil, replayEnabled: false, replay: nil)
        var count = 0
        for second in 1...3601 {
            let now = 10 + Double(second) + 0.03
            let sample = probe.sample(at: now) { second == 120 ? nil : empty }
            if second == 120 || second == 3601 {
                XCTAssertNil(sample)
            } else {
                XCTAssertEqual(sample?.second, second)
                count += 1
            }
            XCTAssertNil(probe.sample(at: now + 0.3) { empty })
        }
        XCTAssertEqual(count, 3599)
    }

    func testDelayedFramesCannotCreateFlashesAndMissingReceiptsDoNotCount() {
        let flash = HardwareFlash()
        flash.observe(lit: false, at: 0)
        flash.observe(lit: true, at: 1)
        XCTAssertEqual(flash.recent().count, 0)
        let timing = CaptureTiming()
        for i in 0..<100 {
            let host = Double(i) + 10
            timing.input(frame: Double(i), host: host, presentation: host - 0.025)
            timing.analyzed(frame: Double(i), host: host + 0.03)
            timing.processed(host: host + 0.031)
        }
        let waiting = timing.snapshot(at: 110)
        XCTAssertEqual(waiting.pendingTimingDepth, 64)
        XCTAssertEqual(waiting.timedReceipts, 0)
        XCTAssertNil(waiting.analysisToUIMS)
        XCTAssertNil(timing.receive(20, host: 110))
        XCTAssertNotNil(timing.receive(99, host: 109.08))
        let final = timing.snapshot(at: 110)
        XCTAssertEqual(final.timedReceipts, 1)
        XCTAssertEqual(final.wholeRunPTS?.within100MS, 0)
        XCTAssertEqual(final.analysisToUIMS?.count, 1)
    }
}
#endif
