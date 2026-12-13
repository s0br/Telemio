import XCTest
@testable import Telemio

final class FaceMeshTests: XCTestCase {
    func testFourBytesPerLandmarkAndHalfStepAccuracy() {
        let points = (0...75).map { index in
            CGPoint(x: CGFloat(index) / 75, y: CGFloat(75 - index) / 75)
        }
        let mesh = FaceSample.PackedLandmarks(wrappedValue: points)
        XCTAssertEqual(mesh.pairs.withUnsafeBytes { $0.count }, 76 * 4)
        let restored = mesh.wrappedValue
        XCTAssertEqual(restored.count, points.count)
        for (source, point) in zip(points, restored) {
            XCTAssertEqual(point.x, source.x, accuracy: 0.5 / 65535 + 1e-15)
            XCTAssertEqual(point.y, source.y, accuracy: 0.5 / 65535 + 1e-15)
        }
    }

    func testMissingAndInvalidPointsDoNotCreateLandmarks() {
        let face = FaceSample(id: 7, box: .zero,
                              points: [.init(x: CGFloat.nan, y: 1), .init(x: 0, y: CGFloat.infinity),
                                       .init(x: -1, y: 0), .init(x: 0, y: 1.1)],
                              quality: 0, brow: nil, eye: nil, mouth: nil)
        XCTAssertFalse(face.hasLandmarks)
        XCTAssertTrue(face.points.isEmpty)
        XCTAssertTrue(HUDSignal.boxOnly(face))
    }

    func testLegacyPointsArrayDecodesInBothDirections() throws {
        let data = Data(#"{"id":3,"box":[[0,0],[1,1]],"points":[[0,1],[0.5,0.45]],"quality":0.9,"eye":-3.25}"#.utf8)
        let face = try JSONDecoder().decode(FaceSample.self, from: data)
        XCTAssertTrue(face.hasLandmarks)
        XCTAssertEqual(face.points.first, CGPoint(x: 0, y: 1))
        XCTAssertEqual(face.eye, -3.25)
        let encoded = try JSONEncoder().encode(face)
        struct LegacyMesh: Decodable { let points: [CGPoint] }
        XCTAssertEqual(try JSONDecoder().decode(LegacyMesh.self, from: encoded).points, face.points)
        XCTAssertEqual(try JSONDecoder().decode(FaceSample.self, from: encoded).points, face.points)
    }
}
