import XCTest
@testable import Telemio

final class VisualHUDTests: XCTestCase {
    private let box = CGRect(x: 0.4, y: 0.2, width: 0.2, height: 0.32)

    func testBoxOnlyShowsPositionAndScaleWithoutInventingLandmarks() throws {
        let face = FaceSample(id: 1, box: box, points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
        XCTAssertEqual(HUDSignal.channels(face, history: [], now: 0), [.centerX, .width])
        XCTAssertEqual(try XCTUnwrap(HUDSignal.centerX.value(face)), 50, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(HUDSignal.width.value(face)), 20, accuracy: 0.001)
        XCTAssertNil(HUDSignal.calibrated(.eye).value(face))
        let warming = FaceSample(id: 1, box: box, points: [], quality: 0.8, brow: nil, eye: nil, mouth: nil)
        XCTAssertTrue(HUDSignal.channels(warming, history: [], now: 1).isEmpty)
    }

    func testSparklinesSplitAtOcclusionAndIgnoreOtherTracksAndFutureReadings() {
        let face = FaceSample(id: 1, box: box, points: [], quality: 1, brow: 5, eye: 4, mouth: nil)
        let other = FaceSample(id: 2, box: box, points: [], quality: 1, brow: 20, eye: 4, mouth: nil)
        let history = [AnalysisFrame(time: 1, faces: [face]), AnalysisFrame(time: 4, faces: [face]),
                       AnalysisFrame(time: 4.1, faces: [other]), AnalysisFrame(time: 4.2, faces: [face]),
                       AnalysisFrame(time: 4.3, faces: [face]), AnalysisFrame(time: 8, faces: [face])]
        let plotted = HUDSignal.calibrated(.brow).segments(history, face: face, now: 4.4)
        XCTAssertEqual(plotted.map { $0.map(\.x) }, [[4], [4.2, 4.3, 4.4]])
        XCTAssertTrue(plotted.joined().allSatisfy { $0.y == 5 })
        XCTAssertTrue(HUDSignal.calibrated(.mouth).segments(history, face: face, now: 4.4).isEmpty)
    }

    func testFiveChartLayoutLeavesTheMomentumAreaClear() throws {
        let available = CGRect(x: 6, y: 6, width: 1660, height: 668)
        let boxes = [CGRect(x: 334, y: 125, width: 155, height: 173),
                     CGRect(x: 1121, y: 125, width: 144, height: 173),
                     CGRect(x: 158, y: 452, width: 125, height: 148),
                     CGRect(x: 699, y: 452, width: 130, height: 148),
                     CGRect(x: 1241, y: 452, width: 133, height: 148)]
        var occupied = boxes
        for box in boxes {
            let chart = try XCTUnwrap(HUDPlacement.panel(near: box, size: CGSize(width: 218, height: 123),
                                                         bounds: available, obstacles: occupied))
            XCTAssertTrue(available.contains(chart))
            XCTAssertFalse(occupied.contains(where: { $0.intersects(chart) }))
            occupied.append(chart)
            let badge = try XCTUnwrap(HUDPlacement.badge(near: box, size: CGSize(width: 180, height: 30),
                                                         bounds: available, obstacles: occupied))
            XCTAssertTrue(available.contains(badge))
            XCTAssertFalse(occupied.contains(where: { $0.intersects(badge) }))
            occupied.append(badge)
        }
    }

    func testOnlyVisibleMilestonesCanAdvanceTheGraphOrBeSelected() {
        let first = Milestone(time: 4, label: "Pricing question", evidence: "", level: 1)
        let offer = Milestone(time: 6, label: "Seller proposed a step", evidence: "", level: 2)
        let second = Milestone(time: 8, label: "Pilot requested", evidence: "", level: 2)
        let later = Milestone(time: 15, label: "Buyer paused", evidence: "", level: 0)
        let invalid = Milestone(time: .nan, label: "", evidence: "", level: 3)
        let trail = GoalTrail([later, second, invalid, first], at: 10)
        XCTAssertTrue(trail.rising)
        XCTAssertEqual(trail.marks, [first, second])
        XCTAssertEqual(trail.closest(to: 14), second)
        XCTAssertFalse(GoalTrail([first, offer], at: 8).rising)
        XCTAssertFalse(GoalTrail([first, second, later], at: 15).rising)
        XCTAssertNil(GoalTrail([first], at: 2).closest(to: 4))
    }

    func testPendingCommitmentAndGoalSpecificOpening() {
        var proposed = SalesCommitment(stage: .proposed, action: "Meet", owner: "Both sides", deadline: "Friday")
        XCTAssertEqual(GoalTrail.pending(proposed), "Awaiting reply")
        proposed.stage = .accepted
        XCTAssertNil(GoalTrail.pending(proposed))
        proposed.deadline = ""
        XCTAssertEqual(GoalTrail.pending(proposed), "No date set")
        proposed.stage = .declined
        XCTAssertEqual(GoalTrail.pending(proposed), "Revisit terms")
        XCTAssertTrue(GoalTrail.openingQuestion("Start a pilot").contains("pilot"))
        XCTAssertTrue(GoalTrail.openingQuestion("Qualify budget").contains("budget"))
    }
}
