import XCTest
@testable import Telemio

final class DetectorExperimentTests: XCTestCase {
    func testProjectionMovesLandmarksAndBoxesToUprightFrame() throws {
        let face = Detection(box: CGRect(x: 0, y: 0, width: 0.5, height: 1),
                             points: [CGPoint(x: 0.5, y: 0.5)], quality: 1,
                             brow: 0, eye: 0, mouth: 1)
        let mapped = WorkingImage.project(face, within: CGRect(x: 0.25, y: 0.5, width: 0.5, height: 0.25))
        XCTAssertEqual(mapped.box, CGRect(x: 0.25, y: 0.5, width: 0.25, height: 0.25))
        XCTAssertEqual(mapped.points, [CGPoint(x: 0.5, y: 0.625)])
        XCTAssertEqual(mapped.mouth, 1)
    }

    func testPostureIsAnIndependentPassAndRetriesDoNotInflateCounts() {
        var m = RecordingMeasurements()
        m.audio = .complete
        m.setPosture(.pending)
        m.startVideo(at: 1)
        var batch = Analyzer.Batch()
        batch.frames = [.init(time: 0, faces: [])]
        batch.trackResets = [.lowSignal: 3]
        batch.globalResets = [.frameGap: 2]
        m.receive(batch, sent: 1, at: 2)
        m.finishVideo(at: 3, success: true)
        XCTAssertFalse(m.finished)
        m.setPosture(.scanning)
        m.setPosture(.complete, framesWithPose: 1, movements: 2)
        XCTAssertTrue(m.finished)
        XCTAssertEqual(m.video.movements, 2)
        XCTAssertNotNil(m.video.poseWallSeconds)
        m.setPosture(nil)
        XCTAssertEqual(m.video.movements, 0)
        XCTAssertNil(m.video.poseWallSeconds)
        XCTAssertEqual(m.video.frames, 1)
        XCTAssertEqual(m.video.trackResets["lowSignal"], 3)
        XCTAssertEqual(m.video.globalResets["frameGap"], 2)
    }

    func testBoundedLongRecordingDistributionsAndExplicitModes() throws {
        var costs = RecordingMeasurements.SampleTimes()
        for i in 0..<100_000 { costs.append(Double(i % 100)) }
        costs.append(2048)
        costs.append(.nan)
        let report = try XCTUnwrap(costs.summary)
        XCTAssertEqual(report.count, 100_001)
        XCTAssertEqual(report.p50, 50)
        XCTAssertEqual(report.p95, 95)
        XCTAssertEqual(report.max, 2048)
        XCTAssertEqual(try MetricsCommand.Options(["f.mov"]).detector, .reference)
        for mode in DetectorMode.allCases {
            XCTAssertEqual(try MetricsCommand.Options(["f.mov", "--detector", mode.rawValue]).detector, mode)
        }
        XCTAssertThrowsError(try MetricsCommand.Options(["f.mov","--detector","fake"]))
    }
}
