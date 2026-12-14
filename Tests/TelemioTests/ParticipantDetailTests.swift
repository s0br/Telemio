import XCTest
@testable import Telemio

final class ParticipantDetailTests: XCTestCase {
    private let viewport = CGSize(width: 266, height: 114)
    private let box = CGRect(x: 0.2, y: 0.15, width: 0.07, height: 0.12)

    private func frame(_ box: CGRect?, at time: Double = 2, id: Int = 5, epoch: UInt64 = 8) -> AnalysisFrame {
        let faces: [FaceSample] = box.map {
            [FaceSample(id: id, box: $0, points: [], quality: 0, brow: nil, eye: nil, mouth: nil)]
        } ?? []
        return AnalysisFrame(time: time, faces: faces, sourceEpoch: epoch)
    }

    private func crop(_ trace: [AnalysisFrame], track: Int? = 5, time: Double = 2,
                      seek: Bool = false, aspect: CGFloat = 16/9) -> ParticipantCrop? {
        ParticipantCrop(selected: track, trace: trace, time: time, seeking: seek, aspect: aspect, viewport: viewport)
    }

    func testOnlyCurrentExplicitTrackCanBeMagnified() throws {
        let trace = [frame(box)]
        XCTAssertNotNil(crop(trace)) // A real box can be inspected without landmark readings.
        XCTAssertNil(crop(trace, track: nil))
        XCTAssertNil(crop(trace, track: 4))
        XCTAssertNil(crop(trace, time: 1.99))
        XCTAssertNil(crop(trace, time: 2.36))
        XCTAssertNil(crop(trace, time: .nan))
        XCTAssertNil(crop(trace, seek: true))
        XCTAssertNil(crop([frame(box, at: 1.96), frame(nil)]))
        XCTAssertNil(crop([frame(box, at: 1.96), frame(box, id: 6)]))
    }

    func testUprightProjectionPreservesEdgesAndAspect() throws {
        for aspect: CGFloat in [16/9, 9/16, 1, 32/9] {
            for b in [box, CGRect(x: 0, y: 0, width: 0.1, height: 0.15),
                      CGRect(x: 0.93, y: 0.88, width: 0.07, height: 0.12),
                      CGRect(x: 0, y: 0, width: 1, height: 1)] {
                let result = try XCTUnwrap(crop([frame(b)], aspect: aspect))
                let picture = result.picture, mark = result.reticle
                XCTAssertEqual(picture.width / picture.height, aspect, accuracy: 1e-7)
                XCTAssertEqual((mark.minX - picture.minX) / picture.width, b.minX, accuracy: 1e-7)
                XCTAssertEqual((mark.minY - picture.minY) / picture.height, b.minY, accuracy: 1e-7)
                XCTAssertEqual(mark.width / picture.width, b.width, accuracy: 1e-7)
                XCTAssertEqual(mark.height / picture.height, b.height, accuracy: 1e-7)
                XCTAssertTrue(CGRect(origin: .zero, size: viewport).insetBy(dx: -1e-6, dy: -1e-6).contains(mark))
            }
        }
    }

    func testSmoothingIsBoundedAndNeverBridgesSourceChangesOrDropouts() throws {
        let now = frame(box)
        let prior = frame(box.offsetBy(dx: 0.01, dy: 0), at: 1.92)
        let exact = try XCTUnwrap(crop([now]))
        let smoothed = try XCTUnwrap(crop([prior, now]))
        XCTAssertLessThan(smoothed.picture.minX, exact.picture.minX)
        XCTAssertEqual(smoothed.reticle.minX, smoothed.picture.minX + box.minX * smoothed.picture.width,
                       accuracy: 1e-7)
        for interruption in [frame(nil, at: 1.96), frame(box, at: 1.96, epoch: 6),
                             frame(box, at: 1.96, id: 7), frame(box.offsetBy(dx: 0.6, dy: 0), at: 1.96)] {
            XCTAssertEqual(crop([prior, interruption, now])?.picture, exact.picture)
        }
        XCTAssertEqual(crop([frame(box.offsetBy(dx: 0.01, dy: 0), at: 1), now])?.picture, exact.picture)
    }

    func testZoomLimitsAndInvalidObservations() throws {
        let tiny = CGRect(x: 0.54, y: 0.52, width: 0.001, height: 0.002)
        XCTAssertEqual(crop([frame(tiny)])?.magnification, 12)
        XCTAssertEqual(crop([frame(CGRect(x: 0, y: 0, width: 1, height: 1))])?.magnification, 1)
        XCTAssertNil(crop([frame(.zero)]))
        XCTAssertNil(crop([frame(box.offsetBy(dx: 2, dy: 0))]))
        XCTAssertNil(crop([frame(CGRect(x: 0, y: CGFloat.nan, width: 1, height: 1))]))
        XCTAssertNil(crop([frame(box)], aspect: .infinity))
        XCTAssertNil(crop([frame(box)], aspect: 0))
    }
}
