import SwiftUI
import XCTest
@testable import Telemio

final class DeliveryStripTests: XCTestCase {
    private func point(_ end: Double, _ db: Double?, _ flags: VoicePoint.Flags = []) -> VoicePoint {
        VoicePoint(time: end, pitchHz: nil, levelDB: db, flags: flags)
    }

    func testSharedClockPreservesGapsAndTrailingDelay() throws {
        let history = DeliveryHistory(
            mic: [point(15, -20), point(15.1, -12), point(29, -30), point(30.1, -20)],
            meeting: [point(29, -30), point(30, -20)], overlaps: [], now: 30)
        XCTAssertEqual(history.mic.count, 2)
        XCTAssertEqual(history.meeting.count, 2)
        XCTAssertEqual(try XCTUnwrap(history.mic.first).center, 0.05 / 15, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(history.mic.last).center, 13.95 / 15, accuracy: 1e-9)
        XCTAssertEqual(history.mic.last?.center, history.meeting.first?.center)
        XCTAssertEqual(history.mic.last?.level, history.meeting.first?.level)
        XCTAssertEqual(try XCTUnwrap(history.meeting.last).center, 14.95 / 15, accuracy: 1e-9)
    }

    func testMeasuredSilenceRemainsVisibleButMissingWindowsAreBlank() throws {
        let history = DeliveryHistory(
            mic: [point(0.1, nil, .digitalSilence), point(0.2, -8, .invalid), point(0.3, nil),
                  point(0.4, .nan), point(0.5, -20), point(.nan, -20)],
            meeting: [], overlaps: [0.1..<0.2], now: 0.5)
        XCTAssertEqual(history.mic.count, 2)
        XCTAssertEqual(try XCTUnwrap(history.mic.first).center, 14.55 / 15, accuracy: 1e-9)
        XCTAssertEqual(history.mic.first?.level, 0)
        XCTAssertGreaterThan(try XCTUnwrap(history.mic.last).level, 0)
        XCTAssertTrue(history.meeting.isEmpty)
        XCTAssertTrue(history.bands.isEmpty)
    }

    func testOverlapBandsClipToVisibleSourceTime() {
        let samples = [point(5.1, -12), point(20, -12)]
        let history = DeliveryHistory(mic: samples, meeting: samples,
            overlaps: [0..<5, 4..<5.5, 19.5..<21, 20..<21, 19..<Double.infinity], now: 20)
        XCTAssertEqual(history.bands, [0..<(0.5 / 15), (14.5 / 15)..<1])
        let invalid = DeliveryHistory(mic: samples, meeting: samples, overlaps: [4..<6], now: .nan)
        XCTAssertTrue(invalid.mic.isEmpty && invalid.meeting.isEmpty && invalid.bands.isEmpty)
    }

    @MainActor
    func testStripKeepsHeightAcrossLayoutChange() throws {
        for width in [330, 599, 600, 1400] {
            let strip = DeliveryStrip(title: "Come back to pricing.",
                reason: "Your speech rhythm is 38% faster than earlier.",
                mic: [point(1, -24)], meeting: [], overlaps: [], now: 1,
                replay: width == 599 ? nil : {}, dismiss: {}, snooze: {})
            let image = try XCTUnwrap(ImageRenderer(content: strip.frame(width: CGFloat(width))).cgImage)
            XCTAssertEqual(image.width, width)
            XCTAssertEqual(image.height, 92)
        }
    }
}
