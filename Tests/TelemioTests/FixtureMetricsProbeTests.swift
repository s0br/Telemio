#if DEBUG
import XCTest
@testable import Telemio

final class FixtureMetricsProbeTests: XCTestCase {
    @MainActor
    func testRequiresOwnedTitleBundleAndSoleOptInArgument() async {
        let flag = ["--qa-live-metrics"]
        let owner = "dev.telemio.fixture-window"
        let title = "Telemio Fixture — Telemio QA Fixture"
        XCTAssertTrue(FixtureMetricsProbe.eligible(arguments: flag, owner: owner, title: title))
        XCTAssertFalse(FixtureMetricsProbe.eligible(arguments: [], owner: owner, title: title))
        XCTAssertFalse(FixtureMetricsProbe.eligible(arguments: flag + ["123"], owner: owner, title: title))
        XCTAssertFalse(FixtureMetricsProbe.eligible(arguments: flag, owner: nil, title: title))
        XCTAssertFalse(FixtureMetricsProbe.eligible(arguments: flag, owner: "other", title: title))
        XCTAssertFalse(FixtureMetricsProbe.eligible(arguments: flag, owner: owner, title: "Other"))
    }

    @MainActor
    func testBoundedClockNoBackfillAndNoText() async throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        session.beginLiveReview(title: "hidden-qa-title")
        session.note = "hidden-qa-note"
        let probe = FixtureMetricsProbe(started: 100)
        var reads = 0
        let samples = [Double.nan, .infinity, 99, 100.99, 101, 101.1, 104.7, 102, 3700, 3701]
            .compactMap { now in
                probe.sample(at: now) {
                    reads += 1
                    return session.liveMetricsSnapshot()
                }
            }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(samples.map(\.second), [1, 4, 3600])
        XCTAssertEqual(samples[0].kind, "liveSample")
        XCTAssertEqual(samples[0].metrics.kind, "live")
        let body = String(decoding: try JSONEncoder().encode(samples), as: UTF8.self)
        XCTAssertFalse(body.contains("hidden-qa"))
        session.stopLive()
    }
}
#endif
