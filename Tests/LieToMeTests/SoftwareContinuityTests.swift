import Foundation
import XCTest
@testable import LieToMe

final class SoftwareContinuityTests: XCTestCase {
    private func detection(_ x: Double) -> Detection {
        Detection(box: CGRect(x: x, y: 0.25, width: 0.1, height: 0.2),
                  points: [], quality: 0, brow: .nan, eye: .nan, mouth: .nan)
    }

    func testNewBoxRequiresConsecutiveConfirmationInStableScene() {
        var tracker = SoftwareFaceBoxes.Continuity()
        let first = detection(0.2), second = detection(0.8)
        let both = [first, second]
        XCTAssertEqual(tracker.filter([first], corroboratedBy: []).count, 1)
        for _ in 0..<2 {
            XCTAssertEqual(tracker.filter(both, corroboratedBy: both).map(\.box), [first.box])
        }
        XCTAssertEqual(tracker.filter([first], corroboratedBy: []).count, 1)
        for _ in 0..<2 {
            XCTAssertEqual(tracker.filter(both, corroboratedBy: both).map(\.box), [first.box])
        }
        XCTAssertEqual(tracker.filter(both, corroboratedBy: both).count, 2)
        XCTAssertEqual(tracker.filter(both, corroboratedBy: []).count, 2)
        XCTAssertEqual(tracker.filter([], corroboratedBy: []).count, 0)
        XCTAssertEqual(tracker.filter(both, corroboratedBy: []).count, 2)
    }

    func testSmallNewBoxCanPersistWithoutSecondScaleAndCutsResetImmediately() {
        var tracker = SoftwareFaceBoxes.Continuity()
        let first = detection(0.2), second = detection(0.8)
        XCTAssertEqual(tracker.filter([first], corroboratedBy: []).count, 1)
        for _ in 0..<7 {
            XCTAssertEqual(tracker.filter([first, second], corroboratedBy: []).count, 1)
        }
        XCTAssertEqual(tracker.filter([first, second], corroboratedBy: []).count, 2)
        let next = [detection(0.35), detection(0.65)]
        XCTAssertEqual(tracker.filter(next, corroboratedBy: []).map(\.box), next.map(\.box))
    }
}
