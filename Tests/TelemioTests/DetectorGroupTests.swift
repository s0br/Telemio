import AVFoundation
import ImageIO
import XCTest
@testable import Telemio

final class DetectorGroupTests: XCTestCase {
    private static func input(_ time: Double, width: Int = 256, height: Int = 192,
                              orientation: CGImagePropertyOrientation = .up,
                              format: OSType = kCVPixelFormatType_32BGRA) throws -> DetectorInput {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary]
        let attributes: CFDictionary? = FaceDetector.supportsSurfaces ? options as CFDictionary : nil
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, attributes, &buffer), kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(image)), 0, CVPixelBufferGetDataSize(image))
        return DetectorInput(image: image, orientation: orientation, time: time, duration: 0.04,
                             readMS: time / 2, decoder: "fixture")
    }

    func testThreeSlotsDeliverInSourceOrderAndFlushTheUnevenTailOnce() throws {
        let group = DetectorGroup()
        let times = [0.0, 0.04, 0.19, 0.23, 0.31]
        var delivered: [Double] = []
        func accept(_ item: DetectorInput, _ output: DetectorOutput) {
            delivered.append(item.time)
            XCTAssertEqual(item.decoder, "fixture")
            XCTAssertEqual(item.readMS, item.time / 2)
            XCTAssertEqual(item.duration, 0.04)
            XCTAssertTrue(output.optimized)
            XCTAssertTrue(output.faces.isEmpty)
            XCTAssertGreaterThanOrEqual(output.detectorMS, 0)
            XCTAssertEqual(output.conversionMS, 0)
        }
        try group.flush { _, _ in XCTFail("Empty group produced a result") }
        for (index, time) in times.enumerated() {
            let item = try Self.input(time, width: index == 0 ? 640 : 256,
                                      orientation: index.isMultiple(of: 2) ? .right : .up)
            try group.push(item, accept: accept)
            XCTAssertEqual(delivered, Array(times.prefix(index < 2 ? 0 : 3)))
        }
        try group.flush(accept)
        try group.flush(accept)
        XCTAssertEqual(delivered, times)
    }

    func testRejectedConsumerStopsDeliveryWithoutReplayingFailedBatch() throws {
        enum Failure: Error { case rejected }
        let group = DetectorGroup()
        var seen: [Double] = []
        func accept(_ item: DetectorInput, _: DetectorOutput) throws {
            seen.append(item.time)
            if item.time == 2 { throw Failure.rejected }
        }
        try group.push(Self.input(1), accept: accept)
        try group.push(Self.input(2), accept: accept)
        XCTAssertThrowsError(try group.push(Self.input(3), accept: accept)) {
            XCTAssertEqual($0 as? Failure, .rejected)
        }
        try group.flush(accept)
        try group.push(Self.input(4), accept: accept)
        try group.flush(accept)
        XCTAssertEqual(seen, [1, 2, 4])
    }

    func testUnsupportedSoftwareBitmapFailsAtItsOrderedTailPosition() throws {
        guard !FaceDetector.supportsSurfaces else { return }
        let group = DetectorGroup()
        var seen: [Double] = []
        func accept(_ item: DetectorInput, _: DetectorOutput) { seen.append(item.time) }
        try group.push(Self.input(1), accept: accept)
        try group.push(Self.input(2, format: kCVPixelFormatType_OneComponent8), accept: accept)
        XCTAssertThrowsError(try group.flush(accept)) {
            XCTAssertEqual($0 as? SoftwareFaceBoxes.Failure, .bitmap)
        }
        try group.push(Self.input(3), accept: accept)
        try group.flush(accept)
        XCTAssertEqual(seen, [1, 3])
    }

    func testCancellationBeforeDispatchAndBetweenCompletions() async throws {
        for beforeDispatch in [true, false] {
            let delivered = try await Task { () throws -> [Double] in
                let group = DetectorGroup()
                var seen: [Double] = []
                for index in 1...2 {
                    try group.push(Self.input(Double(index))) { _, _ in XCTFail("Tail delivered early") }
                }
                if beforeDispatch { withUnsafeCurrentTask { $0?.cancel() } }
                do {
                    try group.flush { input, _ in
                        seen.append(input.time)
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    XCTFail("Cancellation was ignored")
                } catch is CancellationError {}
                return seen
            }.value
            XCTAssertEqual(delivered, beforeDispatch ? [] : [1])
        }
    }

    func testBlankRegionsReacquireFromFullFramesAfterGapsRotationAndReset() throws {
        let work = WorkingImage()
        let detector = FaceDetector(boxesOnly: true)
        let images = try [Self.input(0), Self.input(0.04), Self.input(1), Self.input(1.04, orientation: .left),
                          Self.input(1.08, width: 320), Self.input(0.1)]
        for input in images {
            let result = try work.detect(input, mode: .regions, detector: detector)
            XCTAssertTrue(result.faces.isEmpty)
            XCTAssertFalse(result.optimized)
            XCTAssertGreaterThanOrEqual(result.detectorMS, 0)
            XCTAssertGreaterThanOrEqual(result.conversionMS, 0)
        }
        work.reset()
        let next = try work.detect(Self.input(0), mode: .regions, detector: detector)
        XCTAssertFalse(next.optimized)
        XCTAssertTrue(next.faces.isEmpty)
    }

    func testScalingUsesOrientedLongEdgeAndReturnsToReference() throws {
        let work = WorkingImage()
        let detector = FaceDetector(boxesOnly: true)
        let limit = try Self.input(0, width: 960, orientation: .right)
        XCTAssertFalse(try work.detect(limit, mode: .scaled, detector: detector).optimized)
        let large = try Self.input(0.04, width: 1280, height: 360, orientation: .right)
        let scaled = try work.detect(large, mode: .scaled, detector: detector)
        XCTAssertTrue(scaled.faces.isEmpty)
        XCTAssertGreaterThanOrEqual(scaled.conversionMS, 0)
        // A host without a working Core Image raster may take the full-frame fallback.
        if FaceDetector.supportsSurfaces { XCTAssertTrue(scaled.optimized) }
        let full = try work.detect(large, mode: .reference, detector: detector)
        XCTAssertFalse(full.optimized)
        XCTAssertTrue(full.faces.isEmpty)
        for mode in DetectorMode.allCases {
            XCTAssertEqual(mode.effective, FaceDetector.supportsSurfaces ? mode : .reference)
        }
    }

    func testNonSquareCropProjectsGeometryOnceAndPreservesMissingMeasurements() {
        let face = Detection(box: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25),
                             points: [.zero, CGPoint(x: 1, y: 1)], quality: 0.8,
                             brow: .nan, eye: 0.1, mouth: 0.05, geometry: FaceGeometry(yaw: -12))
        let projected = WorkingImage.project(face, within: CGRect(x: 0.125, y: 0.25, width: 0.25, height: 0.5))
        XCTAssertEqual(projected.box, CGRect(x: 0.1875, y: 0.5, width: 0.125, height: 0.125))
        XCTAssertEqual(projected.points, [CGPoint(x: 0.125, y: 0.25), CGPoint(x: 0.375, y: 0.75)])
        XCTAssertTrue(projected.brow.isNaN)
        XCTAssertEqual(projected.geometry?.yaw, -12)
        XCTAssertEqual(projected.quality, face.quality)
        XCTAssertEqual(projected.eye, face.eye)
        XCTAssertEqual(projected.mouth, face.mouth)
    }
}
