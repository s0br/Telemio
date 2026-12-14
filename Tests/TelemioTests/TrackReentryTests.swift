import CoreVideo
import Foundation
import XCTest
@testable import Telemio

final class TrackReentryTests: XCTestCase {
    private func detection(_ x: Double, brow: Double = 0.2) -> Detection {
        Detection(box: CGRect(x: x, y: 0.2, width: 0.12, height: 0.24),
                  points: [], quality: 0.95, brow: brow, eye: 0.1, mouth: 0.01)
    }

    func testMissedTrackCannotRevivePastDeadlineDuringIrregularDelivery() throws {
        var created: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA,
                                           nil, &created), kCVReturnSuccess)
        let buffer = try XCTUnwrap(created)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)), 30,
               CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let cuts = SceneCuts()
        let motion = MotionEngine()
        func step(_ time: Double, _ faces: [Detection]) -> (SceneCuts.Change, AnalysisFrame) {
            let change = cuts.inspect(buffer, orientation: .up, faces: faces, at: time)
            let frame = motion.process(faces, at: time, change: change).frame
            cuts.remember(frame)
            return (change, frame)
        }

        let left = detection(0.1), right = detection(0.7)
        for i in 0...12 { _ = step(Double(i) / 10, [left, right]) }
        _ = step(1.24, [right])
        let (back, pair) = step(1.40, [right, left])
        XCTAssertFalse(back.changed)
        XCTAssertEqual(pair.faces.map(\.id), [2, 1])
        XCTAssertNotNil(pair.faces.last?.brow)

        // No callback arrived at 1.60 to retire the missing tile.
        _ = step(1.44, [right])
        let (late, replacement) = step(1.63, [detection(0.1, brow: 0.4), right])
        XCTAssertNil(late.global)
        XCTAssertEqual(late.retired, [1: .missing])
        XCTAssertEqual(replacement.faces.map(\.id), [3, 2])
        XCTAssertNil(replacement.faces.first?.brow)
        XCTAssertNotNil(replacement.faces.last?.brow)

        // Sparse input alone, without a missed detection, must not fragment tracks.
        let (slow, unchanged) = step(1.93, [right, left])
        XCTAssertFalse(slow.changed)
        XCTAssertEqual(unchanged.faces.map(\.id), [2, 3])
    }
}
