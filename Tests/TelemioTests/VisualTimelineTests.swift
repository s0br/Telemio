import XCTest
@testable import Telemio

final class VisualTimelineTests: XCTestCase {
    private func line(_ label: String, _ start: Double, _ end: Double) -> TranscriptLine {
        .init(start: start, end: end, speaker: label, text: "Words")
    }

    func testUnknownAndMissingLabelsKeepOriginalHeight() {
        let plot = CaptionLaneCache.Plot(lines: [line(" ", 1, 2), line("Unknown", 3, 4)], duration: 10, expanded: true)
        XCTAssertFalse(plot.named)
        XCTAssertEqual(plot.lanes.map(\.label), ["Captions"])
        XCTAssertEqual(plot.lanes[0].intervals, [1..<2, 3..<4])
        XCTAssertEqual(plot.height, 123)
        let empty = CaptionLaneCache.Plot(lines: [], duration: 0, expanded: true)
        XCTAssertFalse(empty.named)
        XCTAssertEqual(empty.height, 123)
        XCTAssertTrue(empty.lanes[0].bars.isEmpty)
    }

    func testCaptionBoundariesOverlappingPeopleAndUnlabelledSpeech() {
        let plot = CaptionLaneCache.Plot(lines: [line(" Alex ", 1, 4), line("Kim", 3, 9),
            line("alex", 3, 5), line("", 0, 1), line("Kim", 8, 11)], duration: 10, expanded: true)
        XCTAssertTrue(plot.named)
        XCTAssertEqual(plot.lanes.map(\.label), ["Alex", "Kim", "Unlabelled"])
        XCTAssertEqual(plot.lanes.map(\.intervals), [[1..<5], [3..<10], [0..<1]])
        XCTAssertTrue(plot.lanes[0].active(at: 3))
        XCTAssertTrue(plot.lanes[1].active(at: 3))
        XCTAssertFalse(plot.lanes[0].active(at: 5))
        XCTAssertFalse(plot.lanes[2].active(at: 1))
        XCTAssertEqual(plot.lanes[0].bars.boundingRect.minX, 0.1, accuracy: 0.0001)
        XCTAssertEqual(plot.lanes[1].bars.boundingRect.maxX, 1, accuracy: 0.0001)
    }

    func testLargeCallKeepsFiveNamesAndConsolidatesRemainingLanes() {
        let labels = ["A", "B", "C", "D", "E", "F", "G", ""]
        let lines = labels.enumerated().map { line($1, Double($0), Double($0) + 0.5) }
        let plot = CaptionLaneCache.Plot(lines: lines, duration: 10, expanded: true)
        XCTAssertEqual(plot.lanes.map(\.label), ["A", "B", "C", "D", "E", "Other"])
        XCTAssertEqual(plot.height, 203)
        XCTAssertEqual(plot.lanes.last?.intervals.count, 3)
        XCTAssertTrue(plot.lanes[5].active(at: 7.25))
        XCTAssertFalse(plot.lanes[4].active(at: 7.25))
        let five = CaptionLaneCache.Plot(lines: Array(lines.prefix(5)) + [line("Speaker", 5, 8)],
                                         duration: 10, expanded: true)
        XCTAssertEqual(five.lanes.last?.label, "Unlabelled")
        let collapsed = CaptionLaneCache.Plot(lines: lines, duration: 10, expanded: false)
        XCTAssertFalse(collapsed.named)
        XCTAssertEqual(collapsed.height, 123)
        XCTAssertEqual(collapsed.lanes.first?.intervals.count, 8)
    }

    func testCacheHandlesEditsDurationChangesAndInvalidTimes() {
        let invalid = [line("Invalid", -1, 3), line("Invalid", .nan, 3), line("Invalid", 1, 1),
                       line("Invalid", 1, .infinity), line("Invalid", 21, 22)]
        let empty = CaptionLaneCache.Plot(lines: invalid, duration: 20, expanded: true)
        XCTAssertFalse(empty.named)
        let cache = CaptionLaneCache()
        let source = [line("One", 1, 2)]
        let original = cache.plot(source, duration: 2, expanded: true)
        XCTAssertTrue(original === cache.plot(source, duration: 2, expanded: true))
        XCTAssertFalse(original === cache.plot(source, duration: 2, expanded: false))
        let edited = cache.plot([line("Two", 1, 2)], duration: 2, expanded: true)
        XCTAssertEqual(edited.lanes[0].label, "Two")
        XCTAssertFalse(edited === cache.plot([line("Two", 1, 2)], duration: 1, expanded: true))
    }

    @MainActor
    func testLongRecordingMarkerLayerReusesStorageAndInvalidatesSameSizeEdits() {
        let events = (0..<10_000).map { i in
            MotionEvent(track: i % 3, start: Double(i) / 4, end: Double(i) / 4 + 0.14, label: "Motion", change: 1)
        }
        func layer(_ input: [MotionEvent], track: Int? = nil, extra: CGFloat = 0,
                   duration: Double = 2520, goals: [Milestone] = [], marks: [MomentMark] = []) -> TimelineMarkerLayer {
            .init(events: input, selected: track, milestones: goals, marks: marks,
                  duration: duration, gutter: 108, laneHeight: 20, extra: extra)
        }
        let full = layer(events)
        XCTAssertEqual(full, layer(events))
        XCTAssertEqual(full, layer(events.map { $0 }))
        XCTAssertNotEqual(full, layer(events, track: 1))
        XCTAssertNotEqual(full, layer(events, extra: 16))
        XCTAssertNotEqual(full, layer(events, duration: 2521))
        XCTAssertNotEqual(full, layer(events, goals: [.init(time: 12, label: "Proposal", evidence: "", level: 1)]))
        XCTAssertNotEqual(full, layer(events, marks: [.init(time: 7.45, label: "Review")]))
        var edited = events
        let source = edited[5327]
        edited[5327] = .init(track: source.track, start: source.start + 0.001, end: source.end,
                            label: source.label, change: source.change)
        XCTAssertNotEqual(full, layer(edited))
        edited[5327] = .init(track: 0, start: source.start, end: source.end, label: source.label, change: source.change)
        XCTAssertNotEqual(full, layer(edited))
    }
}
