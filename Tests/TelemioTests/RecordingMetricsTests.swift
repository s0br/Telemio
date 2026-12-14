import XCTest
import CoreMedia
@testable import Telemio

final class RecordingMetricsTests: XCTestCase {
    func testNinetyKHzFrameRequestCannotSelectPreviousFrame() {
        let target = 6002.0 / 90_000
        let request = FrameExport.requestTime(target, indexed: true).seconds
        XCTAssertGreaterThanOrEqual(request, target)
        XCTAssertLessThanOrEqual(FrameExport.requestTime(target, indexed: false).seconds, target)
        XCTAssertTrue(FrameExport.matches(request, target))
        XCTAssertFalse(FrameExport.matches(3001.0 / 90_000, target))
        XCTAssertFalse(FrameExport.matches(.nan, target))
    }

    func testPercentilesAreFrameWeightedAndDoNotReplaceMissingValues() throws {
        var metrics = RecordingMeasurements()
        metrics.audio = .noTrack
        metrics.startVideo(at: 1)
        let face = FaceSample(id: 1, box: .zero, points: [.zero], quality: 1, brow: 0, eye: nil, mouth: -2)
        let box = FaceSample(id: 2, box: .zero, points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
        var first = Analyzer.Batch()
        first.frames = [AnalysisFrame(time: 2, faces: [box])]
        first.frameCostsMS = [100]
        first.detectorCostsMS = [75]
        metrics.receive(first, sent: 1.1, at: 1.25)
        var rest = Analyzer.Batch()
        rest.frames = (1...19).map { AnalysisFrame(time: 2 + Double($0)/10, faces: [box, face]) }
        rest.frameCostsMS = Array(repeating: 2, count: 19)
        rest.detectorCostsMS = Array(repeating: 1, count: 19)
        metrics.receive(rest, sent: 1.88, at: 1.9)
        XCTAssertFalse(metrics.finished)
        metrics.finishVideo(at: 3, success: true)
        let v = metrics.video
        XCTAssertTrue(metrics.finished)
        XCTAssertEqual(v.analysisMS?.p95, 2)
        XCTAssertEqual(v.analysisMS?.max, 100)
        XCTAssertEqual(v.detectorMS?.p50, 1)
        XCTAssertEqual(v.batchDeliveryMS?.count, 2)
        XCTAssertEqual(v.firstBatchMS, 250)
        XCTAssertEqual(try XCTUnwrap(v.firstLandmarkBatchMS), 900, accuracy: 0.001)
        XCTAssertEqual(v.peakFaces, 2)
        XCTAssertEqual(v.framesWithLandmarks, 19)
        XCTAssertEqual(v.faceSamples, 39)
        XCTAssertEqual(v.browReadings, 19)
        XCTAssertEqual(v.eyeReadings, 0)
        XCTAssertEqual(v.mouthReadings, 19)
        XCTAssertEqual(v.framesPerSecond, 10)
        XCTAssertEqual(try XCTUnwrap(v.mediaSecondsPerSecond), 0.95, accuracy: 0.0001)
        metrics.startVideo(at: 5)
        XCTAssertEqual(metrics.audio, .noTrack)
        XCTAssertFalse(metrics.finished)
        metrics.finishVideo(at: 6, success: true)
        XCTAssertEqual(metrics.video.state, .failed)
        XCTAssertNil(metrics.video.analysisMS)
        XCTAssertNil(metrics.video.firstLandmarkBatchMS)
        XCTAssertNil(metrics.video.lastPTS)
        XCTAssertNil(RecordingMeasurements.Times([.nan, .infinity, -1]))
    }

    @MainActor
    func testSessionProbeComparesActualStillsOnForwardAndBackwardSeeks() async throws {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("Install FFmpeg for the recording probe fixture") }
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: movie) }
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i",
                             "color=c=black:size=160x120:rate=10:duration=2", "-c:v", "mjpeg", movie.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let result = await MetricsCommand.run([movie.path, "--seek", "1.4,0.7", "--timeout", "30"])
        XCTAssertEqual(result.code, 0, result.json)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
        let checks = try XCTUnwrap(doc["seeks"] as? [[String: Any]])
        XCTAssertEqual(checks.compactMap { $0["comparisonPTS"] as? [Double] }, [[0.4, 1.4], [0.0, 0.7]])
        XCTAssertEqual((doc["audio"] as? [String: Any])?["state"] as? String, "noTrack")
        XCTAssertEqual((doc["video"] as? [String: Any])?["frames"] as? Int, 20)
    }

    func testOptionsRejectMalformedValuesAndUnknownCommands() throws {
        let valid = try MetricsCommand.Options(["v.mov", "--captions", "a.srt", "--seek", "1,3.5,0",
                                                "--posture", "--require-audio", "--require-landmarks"])
        XCTAssertEqual(valid.seeks, [1, 3.5, 0])
        XCTAssertTrue(valid.posture && valid.requireAudio && valid.requireLandmarks)
        for invalid in [["--seek","nan"], ["--seek","inf"], ["--seek","-1"], ["--seek","1,,2"],
                        ["--seek", String(repeating: "0,", count: 32) + "0"], ["--captions"], ["--timeout","0"],
                        ["--posture","--posture"], ["--foo"], ["--seek"], ["--timeout", "NaN"]] {
            XCTAssertThrowsError(try MetricsCommand.Options(["v.mov"] + invalid))
        }
    }

    @MainActor
    func testReportKeepsPrivateDataOutAndFailureChecksAreExplicit() throws {
        let s = Session(readHistory: false)
        defer { s.shutdown() }
        s.lines = [TranscriptLine(start: 0, end: 1, speaker: "Name-Private", text: "Caption-Private"),
                   TranscriptLine(start: 1, end: 2, speaker: "", text: "Quote-Private")]
        s.note = "Note-Private"
        s.voice.append([VoicePoint(time: 2, pitchHz: nil, levelDB: -12)])
        let report = s.recordingReport()
        let json = String(decoding: try report.data(), as: UTF8.self)
        XCTAssertFalse(json.contains("Private"))
        XCTAssertFalse(json.contains("levelDB"))
        XCTAssertFalse(json.contains("/Users/"))
        XCTAssertEqual(report.captions, 2)
        XCTAssertEqual(report.labelledCaptions, 1)
        XCTAssertEqual(report.audio.pitchedWindows, 0)
        XCTAssertEqual(report.audio.levelWindows, 1)
        let options = try MetricsCommand.Options(["v.mov", "--require-landmarks", "--require-audio"])
        XCTAssertEqual(MetricsCommand.evaluate(report, options: options), ["video", "audio", "landmarks"])
    }

    @MainActor
    func testCommandErrorsAreMachineReadableAndRedacted() async throws {
        for (args, status) in [(["--bad"], Int32(2)), (["Missing-Private.mp4", "--captions", "Missing-Private.srt"], 1),
                               (["Missing-Private.mp4", "--timeout", "3"], 1)] {
            let result = await MetricsCommand.run(args)
            XCTAssertEqual(result.code, status)
            XCTAssertFalse(result.json.contains("Private"))
            let object = try JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any]
            XCTAssertNotNil(object?["error"])
        }
    }
}
