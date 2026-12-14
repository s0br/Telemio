import XCTest
@testable import Telemio

final class ParticipantHistoryTests: XCTestCase {
    private func face(_ id: Int = 1, brow: Double? = 2, eye: Double? = -4,
                      mouth: Double? = 8, quality: Double = 0.85, box: Bool = false) -> FaceSample {
        FaceSample(id: id, box: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                   points: box ? [] : [.init(x: 0.4, y: 0.4)], quality: box ? 0 : quality,
                   brow: brow, eye: eye, mouth: mouth)
    }

    private func frame(_ t: Double, _ faces: [FaceSample], epoch: UInt64 = 0) -> AnalysisFrame {
        AnalysisFrame(time: t, faces: faces, sourceEpoch: epoch)
    }

    func testChartSplitsWeakMissingAndDiscontinuousSignalsPerChannel() {
        let history = ParticipantHistory()
        history.append([
            frame(0, [face(2, brow: 50), face(brow: 0)]),
            frame(0.04, [face(eye: nil)]),
            frame(0.08, [face(brow: -7)]),
            frame(0.12, [face(2)]),
            frame(0.16, [face()]),
            frame(0.20, [face(quality: 0.49)]),
            frame(0.24, [face(mouth: .infinity)]),
            frame(1, [face(quality: 0.5)])
        ])
        let window = history.window(track: 1, at: 1)
        XCTAssertEqual(window.segments(for: .brow).map { $0.map(\.y) }, [[0, 2, -7], [2], [2], [2]])
        XCTAssertEqual(window.segments(for: .eye).map { $0.map(\.x) }, [[0], [0.08], [0.16], [0.24], [1]])
        XCTAssertEqual(window.segments(for: .mouth).map { $0.map(\.x) }, [[0, 0.04, 0.08], [0.16], [1]])
        XCTAssertTrue(window.segments(for: .width).isEmpty)
        XCTAssertTrue(history.window(track: 3, at: 1).segments(for: .brow).isEmpty)
        XCTAssertEqual(history.window(track: 2, at: 1).segments(for: .brow).first?.first?.y, 50)
    }

    func testBoxPositionsNeverSubstituteForLandmarkValues() {
        let history = ParticipantHistory()
        history.append([frame(1, [face(box: true)]), frame(1.1, [face()]), frame(1.2, [face(box: true)])])
        let window = history.window(track: 1, at: 2)
        XCTAssertEqual(window.segments(for: .centerX).map { $0.map(\.y) }, [[50], [50]])
        XCTAssertEqual(window.segments(for: .width).map { $0.map(\.x) }, [[1], [1.2]])
        XCTAssertEqual(window.segments(for: .calibrated(.eye)), [[CGPoint(x: 1.1, y: -4)]])
    }

    func testSeekingUsesSelectedSceneAndConfirmedEventsOnly() {
        let history = ParticipantHistory()
        let movement = MotionEvent(track: 1, start: 4, end: 4.125, label: "Blink", change: -40, sourceEpoch: 7)
        let wrongTrack = MotionEvent(track: 2, start: 4, end: 4.125, label: "Blink", change: -40, sourceEpoch: 7)
        let wrongEpoch = MotionEvent(track: 1, start: 4, end: 4.125, label: "Mouth opened", change: 20, sourceEpoch: 6)
        let crossedCut = MotionEvent(track: 1, start: 4.125, end: 4.25, label: "Mouth opened", change: 20, sourceEpoch: 7)
        history.append([
            frame(4, [face(), face(2)], epoch: 7),
            frame(4.125, [face(), face(2)], epoch: 7),
            frame(4.25, [face(brow: 20)], epoch: 7),
            frame(4.375, [face(brow: -20)], epoch: 8)
        ], cuts: [4.25], events: [wrongTrack, wrongEpoch, movement, crossedCut])
        let future = history.window(track: 1, at: 5)
        XCTAssertEqual(future.segments(for: .brow), [[CGPoint(x: 4.375, y: -20)]])
        XCTAssertTrue(future.events.isEmpty)
        let middle = history.window(track: 1, at: 5, anchor: 4.25)
        XCTAssertEqual(middle.segments(for: .brow), [[CGPoint(x: 4.25, y: 20)]])
        XCTAssertTrue(middle.events.isEmpty)
        let earlier = history.window(track: 1, at: 5, seconds: 1, anchor: 4.125)
        XCTAssertEqual(earlier.start, 4)
        XCTAssertEqual(earlier.end, 5)
        XCTAssertEqual(earlier.events.map(\.label), ["Blink"])
        XCTAssertEqual(earlier.segments(for: .brow).first?.map(\.x), [4, 4.125])
        XCTAssertTrue(history.window(track: 1, at: 4.12).events.isEmpty)
        XCTAssertEqual(history.window(track: 1, at: 4.125).events.first?.confirmation, 4.125)
    }

    func testReplayNeverRewritesHistoryOrDuplicatesCuesOnRejectedWrites() {
        let history = ParticipantHistory()
        let cue = MotionEvent(track: 1, start: 1, end: 1.125, label: "Blink", change: -50)
        history.append([frame(1, [face()]), frame(1.125, [face()])], events: [cue])
        history.append([frame(.nan, []), frame(.infinity, []), frame(-1, []),
                        frame(1.125, [face(brow: 60)]), frame(1, [])], cuts: [1.125], events: [cue])
        history.append([frame(1.25, [face(), face(brow: 100)])], events: [cue])
        let visible = history.window(track: 1, at: 1.25)
        XCTAssertEqual(visible.segments(for: .brow).map { $0.map(\.y) }, [[2, 2, 2]])
        XCTAssertEqual(visible.events.count, 1)
        XCTAssertTrue(history.window(track: 1, at: .infinity).segments(for: .mouth).isEmpty)
        XCTAssertTrue(history.window(track: 1, at: 1, seconds: -.infinity).events.isEmpty)
    }

    func testOnePixelPreservesRealExtremaEndpointsAndOcclusion() {
        let history = ParticipantHistory()
        let values: [Double] = [1, 3, 50, 10, -37, 0, 2]
        history.append(values.enumerated().map { frame(Double($0.offset) / 64, [face(brow: $0.element)]) })
        history.append([frame(0.125, []), frame(0.1875, [face(brow: 18)])])
        let window = history.window(track: 1, at: 1, columns: 1)
        let chart = window.segments(for: .brow)
        XCTAssertEqual(chart.map { $0.map(\.y) }, [[1, 50, -37, 2], [18]])
        XCTAssertEqual(chart.first?.map(\.x), [0, 0.03125, 0.0625, 0.09375])
    }

    func testPageBoundaryContinuityEvictionAndClose() {
        let history = ParticipantHistory(pageLimit: 2)
        let frames = (0...512).map { frame(Double($0) / 32, [face()]) }
        history.append(Array(frames.prefix(512)))
        XCTAssertEqual(history.window(track: 1, at: 16, columns: 512).segments(for: .brow).map(\.count), [512])
        history.append([frames[512]])
        let evicted = history.window(track: 1, at: 7)
        XCTAssertTrue(evicted.limited)
        XCTAssertTrue(evicted.segments(for: .eye).isEmpty)
        let retained = history.window(track: 1, at: 16, seconds: 8)
        XCTAssertFalse(retained.limited)
        XCTAssertEqual(retained.segments(for: .eye).first?.first?.x, 8)
        history.close()
        history.close()
        history.append([frame(17, [face()])])
        XCTAssertTrue(history.window(track: 1, at: 18).segments(for: .eye).isEmpty)
    }

    func testLiveHorizonExpiresOnEmptyFramesAndIncludesExactBoundary() {
        let history = ParticipantHistory(live: true)
        let cue = MotionEvent(track: 1, start: 1, end: 1.25, label: "Blink", change: -30)
        history.append([frame(1, [face()]), frame(1.25, [face()])], events: [cue])
        history.append([frame(31, [])])
        XCTAssertEqual(history.window(track: 1, at: 31).events.count, 1)
        history.append([frame(31.125, [])])
        XCTAssertTrue(history.window(track: 1, at: 2).events.isEmpty)
        XCTAssertEqual(history.window(track: 1, at: 31.125).segments(for: .eye).first?.map(\.x), [1.25])
        history.append([frame(32, [])])
        XCTAssertTrue(history.window(track: 1, at: 2).segments(for: .brow).isEmpty)
    }

    func testOptionalPostureReplacementSharesClockAndPreservesFacialCues() {
        let history = ParticipantHistory()
        let blink = MotionEvent(track: 1, start: 2, end: 2.125, label: "Blink", change: -65)
        let hand = MotionEvent(track: 1, start: 2.125, end: 2.25, label: "Hand near face", change: 20)
        let stale = MotionEvent(track: 1, start: 2, end: 2.25, label: "Lean forward", change: 20, sourceEpoch: 4)
        history.append([frame(2, [face()]), frame(2.125, [face()]), frame(2.25, [face()])], events: [blink])
        history.replacePostureEvents([blink, hand, stale])
        history.replacePostureEvents([hand])
        XCTAssertEqual(history.window(track: 1, at: 2.125).events.map(\.category), [.blink])
        XCTAssertEqual(history.window(track: 1, at: 2.25).events.map(\.category), [.blink, .handNearFace])
        history.replacePostureEvents([])
        XCTAssertEqual(history.window(track: 1, at: 2.25).events.map(\.category), [.blink])
        history.close()
        history.replacePostureEvents([hand])
        XCTAssertTrue(history.window(track: 1, at: 2.25).events.isEmpty)
    }

    func testDisplayDownsamplingPreservesSubsecondExtremeOnLongFlatTrack() throws {
        let history = ParticipantHistory()
        let samples = (0..<3600).map { i in
            frame(Double(i) / 30, [face(brow: i == 2089 ? -85 : 0)])
        }
        history.append(samples)
        let lines = history.window(track: 1, at: 120, seconds: 120, columns: 290).segments(for: .brow)
        XCTAssertEqual(lines.count, 1)
        let line = try XCTUnwrap(lines.first)
        XCTAssertLessThanOrEqual(line.count, 2 * 290 + 2)
        XCTAssertTrue(line.contains(CGPoint(x: 2089.0 / 30, y: -85)))
        XCTAssertEqual(line.last?.x, 3599.0 / 30)
    }
}
