import XCTest
import SwiftUI
@testable import Telemio

final class TimelineAudioTests: XCTestCase {
    private let rect = CGRect(x: 108, y: 80, width: 500, height: 40)

    func testClockOffsetsGapsAndIndependentMissingValues() throws {
        let points = [
            VoicePoint(time: 2.1, pitchHz: 180, levelDB: -10),
            VoicePoint(time: 2.2, pitchHz: nil, levelDB: -20),
            VoicePoint(time: 3.1, pitchHz: 200, levelDB: nil),
            VoicePoint(time: 3.2, pitchHz: .nan, levelDB: -.infinity),
            VoicePoint(time: 5.1, pitchHz: 110, levelDB: 0)
        ]
        let bins = AudioColumn.reduce(points, duration: 5, width: rect.width)
        XCTAssertEqual(bins.count, 3)
        XCTAssertEqual(bins[0].start, 2, accuracy: 0.0001)
        XCTAssertEqual(bins[0].end, 2.1)
        XCTAssertNil(bins[1].firstPitch)
        XCTAssertNil(bins[2].peakDB)
        let plot = TimelineAudioCache().plot(points, duration: 5, rect: rect)
        let x = plot.levels.boundingRect.minX - rect.minX
        XCTAssertEqual(HUDTime.seconds(x: x, width: rect.width, duration: 5), 2, accuracy: 0.0001)
        var starts = 0
        plot.pitch.forEach { if case .move = $0 { starts += 1 } }
        XCTAssertEqual(starts, 2, "Two isolated pitch strokes with no line crossing the silent interval")
    }

    func testBoundedOverviewRetainsLevelPeaksAndPitchExtrema() {
        let points: [VoicePoint] = (1...36_000).map { (i: Int) -> VoicePoint in
            let pitch: Double = i == 12 ? 360 : 90
            let level: Double = i == 10 ? -3 : -55
            return VoicePoint(time: Double(i) / 10, pitchHz: pitch, levelDB: level)
        }
        let bins = AudioColumn.reduce(points, duration: 3600, width: 300)
        XCTAssertEqual(bins.count, 300)
        XCTAssertEqual(bins.first?.peakDB, -3)
        XCTAssertEqual(bins.first?.lowHz, 90)
        XCTAssertEqual(bins.first?.highHz, 360)
        XCTAssertEqual(bins.last?.end, 3600)
        XCTAssertEqual(AudioColumn.reduce(points, duration: 3600, width: 10000).count, 2048)
    }

    func testCacheInvalidatesForRecordingReplacementAndPlotGeometry() {
        let cache = TimelineAudioCache()
        let first = [VoicePoint(time: 1, pitchHz: 120, levelDB: -20)]
        let second = [VoicePoint(time: 1, pitchHz: nil, levelDB: nil)]
        let plot = cache.plot(first, duration: 3, rect: rect)
        XCTAssertTrue(plot === cache.plot(first, duration: 3, rect: rect))
        let replacement = cache.plot(second, duration: 3, rect: rect)
        XCTAssertFalse(plot === replacement)
        XCTAssertTrue(replacement.pitch.isEmpty)
        XCTAssertTrue(replacement.levels.isEmpty)
        let shorter = cache.plot(second, duration: 2, rect: rect)
        XCTAssertFalse(replacement === shorter)
        XCTAssertFalse(shorter === cache.plot(second, duration: 2, rect: rect.insetBy(dx: 10, dy: 0)))
        XCTAssertTrue(AudioColumn.reduce(first, duration: .nan, width: 40).isEmpty)
        XCTAssertTrue(AudioColumn.reduce(first, duration: 40, width: 0).isEmpty)
    }
}
