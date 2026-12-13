import XCTest
@testable import Telemio

final class HUDTests: XCTestCase {
    func testFrameClockRollsOverWithoutLosingMilliseconds() {
        XCTAssertEqual(HUDTime.precise(0.067), "00:00.067")
        XCTAssertEqual(HUDTime.precise(59.9999), "01:00.000")
        XCTAssertEqual(HUDTime.precise(3600.999), "1:00:00.999")
        XCTAssertEqual(HUDTime.precise(.infinity), "—")
    }

    func testRankedReadingsKeepDirectionAndExcludeMissingChannels() {
        let sample = FaceSample(id: 1, box: .zero, points: [], quality: 1,
                                brow: 4, eye: -12, mouth: nil)
        let readings = HUDMetric.ranked(sample)
        XCTAssertEqual(readings.map { $0.0 }, [.eye, .brow])
        XCTAssertEqual(readings.map { HUDMetric.percent($0.1) }, ["-12%", "+4%"])
        XCTAssertEqual(HUDMetric.percent(-0.12), "0%")
        let unavailable = FaceSample(id: 2, box: .zero, points: [], quality: 0,
                                     brow: nil, eye: .nan, mouth: nil)
        XCTAssertTrue(HUDMetric.ranked(unavailable).isEmpty)
    }

    func testPanelAvoidsFacesAndOccupiedSpaceNearEdges() throws {
        let bounds = CGRect(x: 6, y: 6, width: 768, height: 388)
        let face = CGRect(x: 540, y: 20, width: 172, height: 162)
        let size = CGSize(width: 149, height: 99)
        let first = try XCTUnwrap(HUDPlacement.panel(near: face, size: size, bounds: bounds, obstacles: [face]))
        XCTAssertLessThan(first.maxX, face.minX)
        let second = try XCTUnwrap(HUDPlacement.panel(near: face, size: size, bounds: bounds, obstacles: [face, first]))
        XCTAssertTrue(bounds.contains(second))
        XCTAssertFalse(second.intersects(first) || second.intersects(face))
        XCTAssertNil(HUDPlacement.panel(near: bounds, size: size, bounds: bounds, obstacles: [bounds]))
    }

    func testScrubClampsAndHourFormatting() {
        XCTAssertEqual(HUDTime.seconds(x: -15, width: 800, duration: 120), 0)
        XCTAssertEqual(HUDTime.seconds(x: 400, width: 800, duration: 120), 60)
        XCTAssertEqual(HUDTime.seconds(x: 810, width: 800, duration: 120), 120)
        XCTAssertEqual(HUDTime.seconds(x: 4, width: 0, duration: 300), 0)
        XCTAssertEqual(HUDTime.clock(3603), "1:00:03")
    }
}
