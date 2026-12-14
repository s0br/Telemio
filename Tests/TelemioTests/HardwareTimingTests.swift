import XCTest
@testable import Telemio

final class HardwareTimingTests: XCTestCase {
    func testFreshFastFramesCannotEraseEarlierSlowReceiptsOrMissingPTS() throws {
        let timing = CaptureTiming()
        for i in 0..<600 {
            let now = 10 + Double(i)
            timing.input(frame: now, host: now, presentation: i < 30 ? nil : now)
            _ = timing.receive(now, host: now + (i < 160 ? 0.25 : 0.0625))
        }
        let snapshot = timing.snapshot(at: 611)
        XCTAssertEqual(snapshot.framePTSToUIMS?.p95, 62.5)
        let whole = try XCTUnwrap(snapshot.wholeRunPTS)
        XCTAssertEqual(snapshot.timedReceipts, 600)
        XCTAssertEqual(whole.count, 570)
        XCTAssertEqual(whole.within100MS, 440)
        XCTAssertEqual(whole.p95UpperMS, 250)
        XCTAssertEqual(whole.p50UpperMS, 63)
        XCTAssertEqual(whole.over1000MS, 0)
    }

    func testThresholdBoundaryAndOverflowNeverMisrepresentP95() {
        var histogram = ReceiptHistogram()
        XCTAssertNil(histogram.summary().p50UpperMS)
        for n in [Double.nan, -Double.infinity, -2, 100, 100.001, 2030] { histogram.observe(n) }
        let result = histogram.summary()
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result.within100MS, 1)
        XCTAssertEqual(result.over1000MS, 1)
        XCTAssertEqual(result.p50UpperMS, 101)
        XCTAssertNil(result.p95UpperMS)
    }

    #if DEBUG
    @MainActor func testFixtureMonitorRejectsOtherSourcesAndKeepsRunsSeparate() async throws {
        XCTAssertEqual(FixtureMetricsProbe.stimulus("Any — tiles-7 — Telemio QA Fixture"), "tiles-7")
        XCTAssertEqual(FixtureMetricsProbe.stimulus("Any — movie-audio — Telemio QA Fixture"), "movie-audio")
        XCTAssertNil(FixtureMetricsProbe.stimulus("Any — customer — Telemio QA Fixture"))
        XCTAssertNil(FixtureMetricsProbe.stimulus("Any — tiles-99 — Telemio QA Fixture"))
        let a = FixtureMetricsProbe(started: 0)
        let b = FixtureMetricsProbe(started: 0)
        XCTAssertNotEqual(a.runID, b.runID)
    }
    #endif
}
