import CoreVideo
import Foundation
import XCTest
@testable import Telemio

final class PlanB1Tests: XCTestCase {
    private func detection(_ box: CGRect, quality: Double = 0.9) -> Detection {
        Detection(box: box, points: [CGPoint(x: box.midX, y: box.midY)], quality: quality,
                  brow: 0.2, eye: 0.15, mouth: 0.02)
    }

    func testEdgeCropMapsUsingOriginalPixels() throws {
        let tiny = CGRect(x: 0, y: 0.3, width: 0.01, height: 0.1)
        XCTAssertNil(FocusedAnalysis.Region(target: tiny, width: 640, height: 480, padding: 0.42))
        let target = CGRect(x: 0, y: 0.25, width: 0.25, height: 0.25)
        let region = try XCTUnwrap(FocusedAnalysis.Region(target: target, width: 400, height: 800, padding: 0.5))
        XCTAssertEqual(region.pixels, CGRect(x: 0, y: 100, width: 150, height: 400))
        let mapped = region.mapped(detection(CGRect(x: 0, y: 0.25, width: 2.0/3.0, height: 0.5)))
        XCTAssertEqual(mapped.box.width, target.width, accuracy: 1e-7)
        XCTAssertEqual(mapped.box.minY, target.minY, accuracy: 1e-7)
        XCTAssertEqual(mapped.points[0].x, target.midX, accuracy: 1e-7)
        XCTAssertEqual(mapped.points[0].y, target.midY, accuracy: 1e-7)
        XCTAssertEqual(mapped.eye, 0.15)
    }

    func testAmbiguousMissingOrWeakSecondPassDoesNotInheritTrack() throws {
        let box = CGRect(x: 0.1, y: 0.2, width: 0.14, height: 0.25)
        let good = detection(box)
        let far = detection(box.offsetBy(dx: 0.5, dy: 0))
        XCTAssertEqual(try FocusedAnalysis.select([far,good], target: box, neighbors: [far.box])?.box, box)
        XCTAssertNil(try FocusedAnalysis.select([far], target: box, neighbors: []))
        XCTAssertNil(try FocusedAnalysis.select([detection(box,quality: 0.3)], target: box, neighbors: []))
        XCTAssertThrowsError(try FocusedAnalysis.select([good,good], target: box, neighbors: []))
        XCTAssertThrowsError(try FocusedAnalysis.select([good], target: box, neighbors: [box.offsetBy(dx: 0.03, dy: 0)]))
    }

    func testArrivalElsewhereCannotMaskMergedNeighbors() throws {
        var raw: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 96,64,kCVPixelFormatType_32BGRA,nil,&raw),kCVReturnSuccess)
        let image = try XCTUnwrap(raw)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(image,[]),kCVReturnSuccess)
        memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(image)), 90,
               CVPixelBufferGetBytesPerRow(image) * CVPixelBufferGetHeight(image))
        CVPixelBufferUnlockBaseAddress(image,[])
        let cuts = SceneCuts(), motion = MotionEngine()
        func step(_ time: Double, _ x: [Double]) -> (SceneCuts.Change, AnalysisFrame) {
            let faces = x.map { detection(CGRect(x:$0, y:0.2, width:0.12, height:0.24)) }
            let change = cuts.inspect(image, orientation:.up, faces:faces, at:time)
            let frame = motion.process(faces, at:time, change:change).frame
            cuts.remember(frame)
            return (change,frame)
        }
        for i in 0...13 { _ = step(Double(i) / 10, [0.10,0.17,0.81]) }
        let (change,frame) = step(1.4, [0.135,0.50,0.81])
        XCTAssertEqual(change.retired,[1:.ambiguous,2:.ambiguous])
        XCTAssertEqual(frame.faces.map(\.id),[4,5,3])
        XCTAssertNil(frame.faces.first?.brow)
        XCTAssertNotNil(frame.faces.last?.brow)
    }

    func testCancellationWinsBeforeDecode() async {
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FocusedAnalysis.run(URL(fileURLWithPath:"/no-input"),
                frame:AnalysisFrame(time:0,faces:[]),track:1)
        }
        do { _ = try await job.value; XCTFail("unexpected decoded frame") }
        catch is CancellationError { }
        catch { XCTFail("cancellation was lost") }
    }
}
