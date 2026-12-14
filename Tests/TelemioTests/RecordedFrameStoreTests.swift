import AVFoundation
import XCTest
@testable import Telemio

final class RecordedFrameStoreTests: XCTestCase {
    private func frame(_ t: Double) -> AnalysisFrame {
        let face = FaceSample(id: 2, box: CGRect(x: 0.1, y: 0.2, width: 0.25, height: 0.3),
                              points: [CGPoint(x: 0.567, y: 0.891)], quality: 0.72,
                              brow: nil, eye: 0.125, mouth: -0.5)
        return AnalysisFrame(time: t, faces: [face])
    }

    func testColdReadKeepsGeometryTimestampCutsAndGaps() throws {
        let store = RecordedFrameStore(pageSize: 3, cacheLimit: 1)
        let frames = [0, 0.04, 0.08, 0.18, 0.19, 0.20, 0.21, 0.55, 0.56, 4.1].map(frame)
        store.append(Array(frames.prefix(2)), cuts: [0.04])
        store.append(Array(frames.dropFirst(2)))
        XCTAssertFalse(store.limited)
        XCTAssertGreaterThan(store.bytes, 0)
        XCTAssertEqual(store.residentCount, 4)
        for t in [4.1, 0.19, 0.04001, 0.42, 1.1, 0.56, 0.04] {
            XCTAssertEqual(store.nearby(at: t).map(\.time), frames.nearby(at: t).map(\.time))
            XCTAssertLessThanOrEqual(store.residentCount, 4)
        }
        let found = try XCTUnwrap(store.exact(at: 0.04))
        XCTAssertTrue(found.cut)
        XCTAssertNil(store.exact(at: 0.04001))
        let restored = try XCTUnwrap(found.frame.faces.first)
        XCTAssertEqual(restored.points, frames[1].faces.first?.points)
        XCTAssertNil(restored.brow)
        XCTAssertEqual(restored.eye, 0.125)
        XCTAssertEqual(restored.mouth, -0.5)
        store.append([frame(.nan), frame(-1), frame(4.1), frame(0.5), frame(.infinity)])
        XCTAssertEqual(store.count, frames.count)
        XCTAssertTrue(store.nearby(at: .nan).isEmpty)
        XCTAssertTrue(store.nearby(at: 2.7).isEmpty)
    }

    func testBoundedDiskPreservesSteppingAfterWrapAndPurgesOnClose() {
        let store = RecordedFrameStore(pageSize: 4, cacheLimit: 1, byteLimit: 2048)
        store.append((0..<1000).map { frame(Double($0) / 20) })
        XCTAssertTrue(store.limited)
        XCTAssertGreaterThan(store.bytes, 0)
        XCTAssertLessThanOrEqual(store.bytes, 2048)
        XCTAssertEqual(store.residentCount, 4)
        XCTAssertEqual(store.count, 1000)
        XCTAssertEqual(store.timestamp(123), 6.15)
        XCTAssertEqual(store.pastEnd(at: 6.16), 124)
        XCTAssertNil(store.timestamp(1000))
        XCTAssertTrue(store.nearby(at: 0.01).isEmpty)
        XCTAssertEqual(store.nearby(at: 49.95).last?.time, 49.95)
        XCTAssertEqual(store.exact(at: 49.60)?.frame.time, 49.60)
        store.close()
        store.close()
        store.append([frame(100)])
        XCTAssertEqual(store.bytes, 0)
        XCTAssertEqual(store.count, 0)
        XCTAssertEqual(store.residentCount, 0)
        XCTAssertNil(store.exact(at: 49.95))
    }

    func testUnevenPageSizesNeverReturnAReusedByteRangeForAnOlderTime() {
        let store = RecordedFrameStore(pageSize: 1, cacheLimit: 1, byteLimit: 2048)
        let values = (0..<200).map { i -> AnalysisFrame in
            let t = Double(i) / 20
            return i.isMultiple(of: 3) ? AnalysisFrame(time: t, faces: []) : frame(t)
        }
        for (i, value) in values.enumerated() {
            store.append([value])
            for j in max(0, i - 15)...i {
                if let match = store.exact(at: values[j].time) {
                    XCTAssertEqual(match.frame.time, values[j].time)
                    XCTAssertEqual(match.frame.faces.count, values[j].faces.count)
                }
            }
        }
        XCTAssertTrue(store.limited)
        XCTAssertLessThanOrEqual(store.bytes, 2048)
    }

    func testNoBackingStoreAndIndexCeilingNeverSubstituteOlderMeasurements() {
        let store = RecordedFrameStore(pageSize: 1, cacheLimit: 1, byteLimit: 0, frameLimit: 3)
        store.append([0, 0.05, 0.1, 0.15].map(frame))
        XCTAssertTrue(store.limited)
        XCTAssertEqual(store.bytes, 0)
        XCTAssertEqual(store.count, 3)
        XCTAssertEqual(store.nearby(at: 0.1).map(\.time), [0.1])
        XCTAssertTrue(store.nearby(at: 0.15).isEmpty)
        XCTAssertTrue(store.nearby(at: 0.05).isEmpty)
    }

    func testBodyOverlayHoldsOnlyMeasuredPosesAndHonorsInvalidations() throws {
        let store = RecordedFrameStore(pageSize: 1, cacheLimit: 1)
        let poses = try [0.05, 0.3].map { t -> AnalysisFrame in
            var value = frame(t)
            value.poses = [try XCTUnwrap(PostureSample(time: t, track: 2,
                joints: [.leftShoulder: CGPoint(x: 0.2, y: 0.65), .rightShoulder: CGPoint(x: 0.4, y: 0.65)],
                size: CGSize(width: 600, height: 400)))]
            return value
        }
        store.append([poses[0], frame(0.12), poses[1]])
        let frames = [0, 0.05, 0.1, 0.12, 0.19, 0.3, 0.49, 0.5].map(frame)
        let output = RecordedPosePass.overlay(frames, from: store)
        XCTAssertEqual(output.map { $0.poses.first?.time }, [nil, 0.05, 0.05, nil, nil, 0.3, 0.3, nil])
        let partial = RecordedPosePass.overlay(frames, from: store, through: 0.05)
        XCTAssertEqual(partial.map { $0.poses.first?.time }, [nil, 0.05, nil, nil, nil, nil, nil, nil])
        XCTAssertEqual(output.map(\.time), frames.map(\.time))
        XCTAssertEqual(output.map { $0.faces.first?.points }, frames.map { $0.faces.first?.points })
    }

    @MainActor
    func testCancellingAndCompletingPosePreservesRealRecordingScan() async throws {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("FFmpeg fixture encoder unavailable") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i",
                             "color=c=black:size=160x120:rate=10:duration=4", "-c:v", "mjpeg", url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        let deadline = CACurrentMediaTime() + 90
        func ready() async throws {
            while !session.recordingMetrics.finished && session.mode == .recording {
                guard CACurrentMediaTime() < deadline else { throw CocoaError(.fileReadUnknown) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        session.load(.local(url), includePosture: true)
        session.togglePosture(false)
        try await ready()
        XCTAssertEqual(session.recordingMetrics.video.frames, 40)
        XCTAssertNil(session.recordingMetrics.posture)
        let initial = session.recordingMetrics.video.wallSeconds
        let pts = try XCTUnwrap(session.currentFrame).time
        XCTAssertGreaterThan(session.replayCacheBytes, 0)
        session.selected = 18
        session.togglePosture(true)
        XCTAssertEqual(session.recordingMetrics.posture, .scanning)
        session.togglePosture(false)
        XCTAssertTrue(session.recordingMetrics.finished)
        XCTAssertEqual(session.currentFrame?.time, pts)
        session.togglePosture(true)
        try await ready()
        // A blank frame on a working detector is a successful empty result.
        // Unsupported Vision execution is a failed pass, even with aligned PTS.
        let metrics = session.recordingMetrics.video
        XCTAssertEqual(metrics.poseRequests,20)
        if metrics.poseFailures == 0 {
            XCTAssertEqual(session.recordingMetrics.posture,.complete)
            XCTAssertNil(metrics.poseVisionError)
        } else {
            XCTAssertEqual(session.recordingMetrics.posture,.failed)
            XCTAssertLessThanOrEqual(metrics.poseFailures,metrics.poseRequests)
            XCTAssertNotNil(metrics.poseVisionError)
        }
        XCTAssertEqual(session.recordingMetrics.video.poseInputFrames, 40)
        XCTAssertEqual(session.recordingMetrics.video.poseMatchedFrames, 40)
        XCTAssertEqual(session.recordingMetrics.video.poseObservations, 0)
        let options = try MetricsCommand.Options([url.path, "--posture"])
        XCTAssertTrue(MetricsCommand.evaluate(session.recordingReport(), options: options).contains("posture"))
        let sparse = RecordedFrameStore()
        sparse.append([frame(0)])
        let partial = try await RecordedPosePass.run(url, faces: sparse, output: RecordedFrameStore()) { _ in }
        XCTAssertFalse(partial.aligned)
        XCTAssertEqual(partial.inputFrames, 40)
        XCTAssertEqual(partial.matchedFrames, 1)
        XCTAssertEqual(session.recordingMetrics.video.wallSeconds, initial)
        XCTAssertEqual(session.recordingMetrics.video.framesWithPose, 0)
        XCTAssertEqual(session.currentFrame?.time, pts)
        XCTAssertEqual(session.selected, 18)
        session.togglePosture(false)
        XCTAssertEqual(session.recordingMetrics.video.wallSeconds, initial)
        session.togglePosture(true)
        session.closeSource()
        XCTAssertEqual(session.replayCacheBytes, 0)
        XCTAssertNil(session.currentFrame)
        XCTAssertNil(session.recordingMetrics.posture)
    }
}
