import XCTest
@testable import Telemio

final class FacePoseJoinTests: XCTestCase {
    private func makeGridBoxes(count: Int) -> [CGRect] {
        (0..<count).map { index in
            let col = index % 9
            let row = index / 9
            return CGRect(
                x: CGFloat(col) * 0.1 + 0.01,
                y: CGFloat(row) * 0.1 + 0.01,
                width: 0.08,
                height: 0.08
            )
        }
    }

    func testReorderedBoxes() {
        let l0 = CGRect(x: 0.0625, y: 0.0625, width: 0.25, height: 0.25)
        let l1 = CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25)
        let l2 = CGRect(x: 0.6875, y: 0.6875, width: 0.25, height: 0.25)

        let p0 = CGRect(x: 0.703125, y: 0.6875, width: 0.25, height: 0.25)
        let p1 = CGRect(x: 0.0625, y: 0.078125, width: 0.25, height: 0.25)
        let p2 = l1

        let matches = FacePoseJoin.matches(landmarks: [l0, l1, l2], poses: [p0, p1, p2])
        XCTAssertEqual(matches, [0: 1, 1: 2, 2: 0])
    }

    func testThresholdsAndNonCompetingOverlap() {
        let unit = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)
        let exactMinMatch = CGRect(x: 0.0, y: 0.0, width: 0.7, height: 1.0)
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [unit], poses: [exactMinMatch]), [0: 0])

        let base = CGRect(x: 0.0, y: 0.0, width: 0.5, height: 0.5)
        let belowMinMatch = CGRect(x: 0.0, y: 0.0, width: 0.34375, height: 0.5)
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [base], poses: [belowMinMatch]), [:])

        let nonCompeting = CGRect(x: 0.0, y: 0.0, width: 0.21875, height: 0.5)
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [base], poses: [base, nonCompeting]), [0: 0])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [base, nonCompeting], poses: [base]), [0: 0])

        let exactCompeting = CGRect(x: 0.0, y: 0.0, width: 0.45, height: 1.0)
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [unit], poses: [unit, exactCompeting]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [unit, exactCompeting], poses: [unit]), [:])
    }

    func testNearTiesAndDuplicatesEitherDirection() {
        let primary = CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)
        let leftShifted = CGRect(x: 0.234375, y: 0.25, width: 0.25, height: 0.25)
        let rightShifted = CGRect(x: 0.265625, y: 0.25, width: 0.25, height: 0.25)
        let competingHalf = CGRect(x: 0.25, y: 0.25, width: 0.125, height: 0.25)

        XCTAssertEqual(FacePoseJoin.matches(landmarks: [primary], poses: [primary, primary]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [primary, primary], poses: [primary]), [:])

        XCTAssertEqual(FacePoseJoin.matches(landmarks: [primary], poses: [leftShifted, rightShifted]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [leftShifted, rightShifted], poses: [primary]), [:])

        XCTAssertEqual(FacePoseJoin.matches(landmarks: [primary], poses: [primary, rightShifted]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [primary, rightShifted], poses: [primary]), [:])

        XCTAssertEqual(FacePoseJoin.matches(landmarks: [primary], poses: [primary, competingHalf]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [primary, competingHalf], poses: [primary]), [:])
    }

    func testOutOfBoundsBoxesRejected() {
        let valid = CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)
        let negativeX = CGRect(x: -0.01, y: 0.25, width: 0.25, height: 0.25)
        let negativeY = CGRect(x: 0.25, y: -0.01, width: 0.25, height: 0.25)
        let overflowX = CGRect(x: 0.8, y: 0.25, width: 0.25, height: 0.25)
        let overflowY = CGRect(x: 0.25, y: 0.8, width: 0.25, height: 0.25)

        for invalid in [negativeX, negativeY, overflowX, overflowY] {
            XCTAssertEqual(FacePoseJoin.matches(landmarks: [invalid], poses: [invalid]), [:])
        }

        let mixed = FacePoseJoin.matches(
            landmarks: [negativeX, valid, overflowX],
            poses: [overflowY, valid, negativeY]
        )
        XCTAssertEqual(mixed, [1: 1])
    }

    func testNegativeWidthAndHeightDoNotStandardize() {
        let negativeWidth = CGRect(x: 0.5, y: 0.25, width: -0.25, height: 0.25)
        let standardized = CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)
        let negativeHeight = CGRect(x: 0.25, y: 0.5, width: 0.25, height: -0.25)

        XCTAssertEqual(FacePoseJoin.matches(landmarks: [negativeWidth], poses: [negativeWidth]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [negativeWidth], poses: [standardized]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [standardized], poses: [negativeWidth]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [negativeHeight], poses: [standardized]), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [standardized], poses: [negativeHeight]), [:])

        XCTAssertEqual(
            FacePoseJoin.matches(landmarks: [standardized, negativeWidth], poses: [standardized]),
            [0: 0]
        )
        XCTAssertEqual(
            FacePoseJoin.matches(landmarks: [standardized], poses: [standardized, negativeWidth]),
            [0: 0]
        )
    }

    func testNonFiniteAndZeroDimensionsRejected() {
        let valid = CGRect(x: 0.125, y: 0.125, width: 0.25, height: 0.25)
        let invalidBoxes: [CGRect] = [
            CGRect.zero,
            CGRect.null,
            CGRect.infinite,
            CGRect(x: 0.25, y: 0.25, width: 0.0, height: 0.25),
            CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.0),
            CGRect(x: CGFloat.nan, y: 0.25, width: 0.25, height: 0.25),
            CGRect(x: 0.25, y: CGFloat.nan, width: 0.25, height: 0.25),
            CGRect(x: 0.25, y: 0.25, width: CGFloat.nan, height: 0.25),
            CGRect(x: 0.25, y: 0.25, width: 0.25, height: CGFloat.nan),
            CGRect(x: 0.25, y: 0.25, width: CGFloat.infinity, height: 0.25),
            CGRect(x: 0.25, y: 0.25, width: 0.25, height: -CGFloat.infinity),
        ]

        for invalid in invalidBoxes {
            XCTAssertEqual(FacePoseJoin.matches(landmarks: [invalid], poses: [invalid]), [:])
            XCTAssertEqual(FacePoseJoin.matches(landmarks: [invalid, valid], poses: [valid, invalid]), [1: 0])
        }
    }

    func testEmptyInputs() {
        let valid = CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [], poses: []), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [valid], poses: []), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: [], poses: [valid]), [:])
    }

    func testIndependentMatchAlongsideCollision() {
        let collidingA = CGRect(x: 0.0625, y: 0.0625, width: 0.25, height: 0.25)
        let collidingB = CGRect(x: 0.078125, y: 0.0625, width: 0.25, height: 0.25)
        let independent = CGRect(x: 0.625, y: 0.625, width: 0.25, height: 0.25)

        XCTAssertEqual(
            FacePoseJoin.matches(
                landmarks: [collidingA, independent],
                poses: [collidingA, collidingB, independent]
            ),
            [1: 2]
        )

        XCTAssertEqual(
            FacePoseJoin.matches(
                landmarks: [collidingA, collidingB, independent],
                poses: [independent, collidingA]
            ),
            [2: 0]
        )

        XCTAssertEqual(
            FacePoseJoin.matches(
                landmarks: [collidingA, collidingB, independent],
                poses: [collidingA, collidingB, independent]
            ),
            [2: 2]
        )
    }

    func testBoundedAt64AndEmptyOver64() {
        let boxes64 = makeGridBoxes(count: 64)
        let reversed64 = Array(boxes64.reversed())
        let matches64 = FacePoseJoin.matches(landmarks: boxes64, poses: reversed64)
        XCTAssertEqual(matches64.count, 64)
        for index in 0..<64 {
            XCTAssertEqual(matches64[index], 63 - index)
        }

        let boxes65 = makeGridBoxes(count: 65)
        XCTAssertEqual(FacePoseJoin.matches(landmarks: boxes65, poses: boxes65), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: boxes65, poses: boxes64), [:])
        XCTAssertEqual(FacePoseJoin.matches(landmarks: boxes64, poses: boxes65), [:])
    }
}
