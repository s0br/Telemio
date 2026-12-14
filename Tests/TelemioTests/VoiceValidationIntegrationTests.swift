import Foundation
import XCTest
@testable import Telemio

/// The time intervals below are defined by the fixture, independently of the
/// analyzer. Synthetic periodic audio exercises the pipeline, not speech accuracy.
final class VoiceValidationIntegrationTests: XCTestCase {
    private typealias Object = [String: Any]

    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "voice-validation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func fixture(in root: URL) throws -> URL {
        guard let tool = FFmpegAudio.installed else { throw XCTSkip("Local FFmpeg required for PCM fixture") }
        let movie = root.appending(path: "private-source.mov")
        let process = Process()
        process.executableURL = tool
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        // Three independent mono tracks. The middle one has a 200 Hz fundamental
        // and harmonics in two more bands. A single test tone is intentionally
        // rejected by the turn detector. The third is shorter than one window.
        process.arguments = [
            "-nostdin", "-v", "error", "-n",
            "-f", "lavfi", "-i", "color=c=black:size=160x120:rate=4:duration=7",
            "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono:d=2",
            "-f", "lavfi", "-i", "aevalsrc=0.25*sin(400*PI*t)+0.1*sin(1200*PI*t)+0.06*sin(2400*PI*t):s=16000:d=4.5",
            "-f", "lavfi", "-i", "sine=frequency=200:sample_rate=16000:duration=0.05",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a",
            "-c:v", "mjpeg", "-c:a", "pcm_s16le", movie.path
        ]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        return movie
    }

    private func score(_ movie: URL, _ json: String) async throws -> Object {
        let labels = movie.deletingLastPathComponent().appending(path: "private-labels.json")
        try Data(json.utf8).write(to: labels, options: .atomic)
        let result = try await VoiceValidation.run(video: movie, annotations: labels)
        for token in ["private-source", "private-labels", "271828", "314159", "\"target\"", "\"speaker\""] {
            XCTAssertFalse(result.contains(token), "Aggregate output leaked \(token)")
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? Object)
    }

    func testSelectedTrackOverlapCorrectionAndNoFaceWindows() async throws {
        let movie = try fixture(in: workspace())
        let report = try await score(movie, """
        {
          "audioTrack": 2,
          "speech": [{"start":0,"end":4.5,"speaker":271828},{"start":2,"end":2.5,"speaker":314159}],
          "corrected": [{"start":0,"end":4.5,"speaker":271828},{"start":2,"end":2.5,"speaker":314159}],
          "sync": [
            {"start":0.25,"end":2.25,"target":{"x":0.25,"y":0.6}},
            {"start":2.5,"end":4.5},
            {"start":5,"end":7,"exclude":true}
          ]
        }
        """)
        XCTAssertEqual(report["kind"] as? String, "voiceValidation")
        XCTAssertEqual(report["schemaVersion"] as? Int, 1)
        XCTAssertEqual(report["audioTrack"] as? Int, 2)
        XCTAssertEqual(report["audioWindows"] as? Int, 45)
        XCTAssertEqual(report["groupedTurns"] as? Int, 1)
        XCTAssertEqual(report["unassignedTurns"] as? Int, 0)
        let before = try XCTUnwrap(report["before"] as? Object)
        XCTAssertEqual(before["referenceSeconds"] as? Double, 5)
        XCTAssertEqual(before["overlapSeconds"] as? Double, 0.5)
        XCTAssertEqual(try XCTUnwrap(before["missSeconds"] as? Double), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(before["errorRate"] as? Double), 0.1, accuracy: 0.0001)
        let after = try XCTUnwrap(report["after"] as? Object)
        XCTAssertEqual(after["errorRate"] as? Double, 0)
        XCTAssertEqual(try XCTUnwrap(report["errorRateChange"] as? Double), -0.1, accuracy: 0.0001)
        let sync = try XCTUnwrap(report["sync"] as? Object)
        XCTAssertEqual(sync["evaluationOnly"] as? Bool, true)
        XCTAssertEqual(sync["windows"] as? Int, 3)
        XCTAssertEqual(sync["excluded"] as? Int, 1)
        XCTAssertEqual(sync["expectedVisible"] as? Int, 1)
        XCTAssertEqual(sync["abstentions"] as? Int, 2)
        XCTAssertEqual(sync["candidates"] as? Int, 0)
        XCTAssertEqual(sync["coverage"] as? Double, 0)
        XCTAssertNil(sync["precision"])
        XCTAssertNil(sync["meanSignedLagMS"])
    }

    func testDefaultSilentTrackAndUnavailableStreams() async throws {
        let movie = try fixture(in: workspace())
        let silent = try await score(movie, #"{"speech":[]}"#)
        XCTAssertEqual(silent["audioTrack"] as? Int, 1)
        XCTAssertEqual(silent["audioWindows"] as? Int, 20)
        XCTAssertEqual(silent["groupedTurns"] as? Int, 0)
        let before = try XCTUnwrap(silent["before"] as? Object)
        XCTAssertNil(before["errorRate"])
        XCTAssertEqual(before["falseAlarmSeconds"] as? Double, 0)
        for key in ["after", "errorRateChange", "sync"] { XCTAssertNil(silent[key]) }

        let expected: [(Int, AudioReader.Failure)] = [(3, .noAudio), (4, .missingTrack)]
        for (track, failure) in expected {
            do {
                _ = try await score(movie, "{\"speech\":[],\"audioTrack\":\(track)}")
                XCTFail("Expected unavailable audio for track \(track)")
            } catch let error as AudioReader.Failure { XCTAssertEqual(error, failure) }
        }
        let tooMany = Array(repeating: #"{"start":0,"end":2}"#, count: 2001).joined(separator: ",")
        let rejected = [
            "{\"speech\":[],\"sync\":[\(tooMany)]}",
            #"{"speech":[{"start":0,"end":8,"speaker":1}]}"#,
            #"{"speech":[],"corrected":[{"start":1,"end":1,"speaker":1}]}"#,
            #"{"speech":[],"sync":[{"start":0,"end":3},{"start":2,"end":4}]}"#,
            #"{"speech":[],"sync":[{"start":6,"end":8}]}"#,
            #"{"speech":[],"sync":[{"start":0,"end":1}]}"#,
            #"{"speech":[],"sync":[{"start":0,"end":2,"target":{"x":-1,"y":0.5}}]}"#
        ]
        for labels in rejected {
            do {
                _ = try await score(movie, labels)
                XCTFail("Invalid annotation accepted")
            } catch SpeechIntervals.Failure.invalid {}
        }
    }

    func testRejectsOversizeMalformedAndRemoteInputsBeforeDecoding() async throws {
        let root = try workspace()
        let missing = root.appending(path: "missing.mov")
        let local = root.appending(path: "labels.json")
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/no-media"))
        for bytes in [Data(), Data(repeating: 32, count: 4_194_305), Data(#"{"speech":[],"audioTrack":0}"#.utf8)] {
            try bytes.write(to: local)
            do {
                _ = try await VoiceValidation.run(video: missing, annotations: local)
                XCTFail("Invalid input accepted")
            } catch SpeechIntervals.Failure.invalid {}
        }
        for (video, labels) in [(remote, local), (missing, remote)] {
            do {
                _ = try await VoiceValidation.run(video: video, annotations: labels)
                XCTFail("Remote input accepted")
            } catch SpeechIntervals.Failure.invalid {}
        }
        try Data(#"{"speech":"wrong type"}"#.utf8).write(to: local)
        do {
            _ = try await VoiceValidation.run(video: missing, annotations: local)
            XCTFail("Malformed annotation accepted")
        } catch is DecodingError {}
    }
}
