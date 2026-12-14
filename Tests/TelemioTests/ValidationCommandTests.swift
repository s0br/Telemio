import Foundation
import XCTest
@testable import Telemio

/// Exercise the command entry points with independently specified files. No
/// permission prompts, network calls, review history or user recordings.
final class ValidationCommandTests: XCTestCase {
    private typealias Object = [String: Any]

    private func workspace() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("private-validation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func write(_ text: String, _ name: String, in directory: URL) throws -> URL {
        let file = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file
    }

    private func report(_ data: Data, excluding forbidden: [String]) throws -> Object {
        let text = String(decoding: data, as: UTF8.self)
        for token in forbidden + ["private-validation-", "PrivateFixture", "transcriptDigest"] {
            XCTAssertFalse(text.contains(token), "Validation report exposed private input")
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    func testResearchCommandReportsUnavailableSignalsAndIndependentReviewerAgreement() async throws {
        guard let ffmpeg = FFmpegAudio.installed else { throw XCTSkip("FFmpeg fixture encoder unavailable") }
        let dir = try workspace()
        let movie = dir.appendingPathComponent("PrivateFixture.mov")
        // Twenty-five black frames at whole-second PTS. The event annotation
        // cannot map to a face. Reviewer agreement is a separate calculation.
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i",
                             "color=c=black:size=160x120:rate=1:duration=25", "-c:v", "mjpeg", movie.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        let labels = try write("""
        {
          "categories":["blink","handNearFace","sustainedOpening"],
          "events":[{"category":"blink","start":4,"tile":{"x":0,"y":0,"width":0.5,"height":1}}],
          "toleranceSeconds":0.1,
          "conditions":[{"kind":"control","start":0,"end":10},{"kind":"lowLight","start":10,"end":24}],
          "reviewers":{
            "first":[{"category":"blink","start":4}],
            "second":[{"category":"blink","start":4.08},{"category":"blink","start":8}]
          },
          "shoulderWindows":[{"start":0,"end":24,"track":1,"cycles":5}],
          "note":"ReviewerPrivateNote"
        }
        """, "PrivateFixture-labels.json", in: dir)
        let output = try await ResearchValidation.run(video: movie, annotations: labels)
        let result = try report(Data(output.utf8), excluding: ["ReviewerPrivateNote", "tile", "width"])
        XCTAssertEqual(result["frames"] as? Int, 25)
        XCTAssertEqual(result["toleranceSeconds"] as? Double, 0.1)
        let scores = try XCTUnwrap(result["scores"] as? [Object])
        XCTAssertEqual(scores.count, 3)
        let blink = try XCTUnwrap(scores.first { $0["category"] as? String == "blink" })
        XCTAssertEqual(blink["status"] as? String, "unmapped")
        XCTAssertEqual(blink["unmappedLabels"] as? Int, 1)
        for score in scores {
            if score["category"] as? String != "blink" { XCTAssertEqual(score["status"] as? String, "unsupported") }
            XCTAssertEqual(score["availableFrames"] as? Int, 0)
            let coverage = try XCTUnwrap(score["coverage"] as? Object)
            XCTAssertEqual(coverage["noFaceFrames"] as? Int, 25)
            XCTAssertEqual(coverage["calibratedSeconds"] as? Double, 0)
            XCTAssertEqual(coverage["distinctPoseObservations"] as? Int, 0)
            for key in ["precision", "recall", "missed", "falsePositivesPerEligibleMinute"] { XCTAssertNil(score[key]) }
        }
        let conditions = try XCTUnwrap(result["conditions"] as? [Object])
        let frameCounts = try conditions.map { entry -> Int in
            let rows = try XCTUnwrap(entry["scores"] as? [Object])
            let coverage = try XCTUnwrap(rows.first?["coverage"] as? Object)
            return try XCTUnwrap(coverage["frames"] as? Int)
        }
        XCTAssertEqual(frameCounts, [10, 14])
        let agreement = try XCTUnwrap(result["reviewerAgreement"] as? [Object])
        let row = try XCTUnwrap(agreement.first { $0["category"] as? String == "blink" })
        XCTAssertEqual(row["matched"] as? Int, 1)
        XCTAssertEqual(try XCTUnwrap(row["onsetF1"] as? Double), 2.0 / 3, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(row["meanAbsoluteDifferenceMS"] as? Double), 80, accuracy: 1e-6)
        XCTAssertEqual(result["shoulderWindowsMeasured"] as? Int, 0)
        XCTAssertNil(result["shoulderMeanAbsoluteError"])
        let windows = try XCTUnwrap(result["shoulderWindows"] as? [Object])
        let window = try XCTUnwrap(windows.first)
        XCTAssertEqual(window["referenceCyclesPerMinute"] as? Double, 12.5)
        XCTAssertNil(window["measuredCyclesPerMinute"])
        let assessment = try XCTUnwrap(window["assessment"] as? Object)
        XCTAssertEqual(assessment["status"] as? String, "missing")

        let late = try write(#"{"events":[{"category":"blink","start":26}]}"#, "late.json", in: dir)
        do {
            _ = try await ResearchValidation.run(video: movie, annotations: late)
            XCTFail("An onset past the end of the decoded recording must fail")
        } catch ResearchValidation.Failure.invalid {}
    }

    func testResearchCommandRejectsBadAnnotationsBeforeOpeningMedia() async throws {
        let dir = try workspace()
        let absent = dir.appendingPathComponent("missing.mov")
        let cases: [(String, ResearchValidation.Failure)] = [
            ("", .local),
            (#"{"events":[]}"#, .empty),
            (#"{"events":[{"category":"blink","start":1,"tile":{"x":0,"y":0,"width":2,"height":1}}]}"#, .tile),
            (#"{"events":[{"category":"blink","start":1}],"toleranceSeconds":3}"#, .invalid)
        ]
        for (text, expected) in cases {
            let labels = try write(text, "invalid.json", in: dir)
            do {
                _ = try await ResearchValidation.run(video: absent, annotations: labels)
                XCTFail("Validation accepted malformed annotation input")
            } catch let error as ResearchValidation.Failure {
                XCTAssertEqual(error, expected)
                XCTAssertNotNil(error.errorDescription)
            }
        }
    }

    func testCaptionCommandComputesTimingAndWordDenominatorsWithoutLeakingText() throws {
        let dir = try workspace()
        let reference = try write("""
        WEBVTT

        00:00:00.000 --> 00:00:01.000
        <v ExampleSeller>alpha blue

        00:00:01.500 --> 00:00:02.000
        <v ExampleBuyer>omega
        """, "PrivateFixture.vtt", in: dir)
        let observed = try write("""
        {"timeBase":"media","segments":[{"s":0.125,"e":0.75,"t":"alpha green","sp":"Unknown"}]}
        """, "captions.json", in: dir)
        let output = try TranscriptValidation.run(["--validate-captions", reference.path, observed.path])
        let result = try report(output, excluding: ["ExampleSeller", "ExampleBuyer", "alpha", "green", "omega"])
        XCTAssertEqual(result["kind"] as? String, "captionValidation")
        XCTAssertEqual(result["referenceWords"] as? Int, 3)
        XCTAssertEqual(result["observedWords"] as? Int, 2)
        XCTAssertEqual(result["wordErrors"] as? Int, 2)
        XCTAssertEqual(try XCTUnwrap(result["wordErrorRate"] as? Double), 2.0 / 3, accuracy: 1e-8)
        XCTAssertEqual(result["alignedCues"] as? Int, 1)
        XCTAssertEqual(result["missingFinalCue"] as? Bool, true)
        XCTAssertEqual(result["unassignedSeconds"] as? Double, 0.625)
        XCTAssertEqual((result["onsetErrorMS"] as? Object)?["mean"] as? Double, 125)
        XCTAssertEqual((result["offsetErrorMS"] as? Object)?["mean"] as? Double, 250)
    }

    func testCoachingCommandChecksStagesCorrectionsAndExactEvidence() throws {
        let dir = try workspace()
        let turns = try write("""
        {"timeBase":"media","segments":[
          {"s":1,"e":2,"sp":"Lee","t":"Could you send the proposal by Monday?"},
          {"s":3,"e":4,"sp":"Ari","t":"Yes, I can."},
          {"s":5,"e":6,"sp":"Ari","t":"Actually, make that Wednesday instead."}
        ]}
        """, "PrivateFixture-turns.json", in: dir)
        let labels = try write("""
        {"schemaVersion":1,"sellers":["Lee"],"buyers":["Ari"],"checks":[
          {"through":1,"preset":0,"expected":"Open","turns":[]},
          {"through":2,"preset":0,"expected":"Proposed","turns":[0],"corrected":false},
          {"through":6,"preset":0,"expected":"Accepted","turns":[0,1,2],"corrected":true,
           "owner":"Ari","deadline":"Wednesday"}
        ]}
        """, "labels.json", in: dir)
        let output = try TranscriptValidation.run(["--validate-coaching", turns.path, labels.path])
        let result = try report(output, excluding: ["Ari", "Lee", "proposal", "Monday", "Wednesday"])
        XCTAssertEqual(result["kind"] as? String, "coachingValidation")
        let groups = try XCTUnwrap(result["groups"] as? [Object])
        let row = try XCTUnwrap(groups.first)
        XCTAssertEqual(row["checks"] as? Int, 3)
        XCTAssertEqual(row["exactStage"] as? Int, 3)
        XCTAssertEqual(row["abstentions"] as? Int, 1)
        XCTAssertEqual(row["evidenceExact"] as? Int, 3)
        XCTAssertEqual(row["ownerExact"] as? Int, 1)
        XCTAssertEqual(row["dateExact"] as? Int, 1)
        XCTAssertEqual(row["precision"] as? Double, 1)
        XCTAssertEqual(row["recall"] as? Double, 1)
        XCTAssertEqual(row["correctionRate"] as? Double, 0.5)
    }

    func testTranscriptCommandRejectsWrongArgumentsAndInvalidInputs() throws {
        let dir = try workspace()
        let transcript = try write(#"{"segments":[{"s":0,"e":1,"sp":"Lee","t":"Words"}]}"#, "valid.json", in: dir)
        let empty = try write("", "empty.json", in: dir)
        let invalid = try write(#"{"segments":[]}"#, "invalid.json", in: dir)
        let badRoles = try write("""
        {"schemaVersion":1,"sellers":["Lee"],"buyers":["Lee"],"checks":[{"through":1,"preset":0,"expected":"Open"}]}
        """, "badRoles.json", in: dir)
        for args in [["--validate-captions"], ["--unsupported", transcript.path, transcript.path],
                     ["--validate-captions", transcript.path, empty.path],
                     ["--validate-captions", invalid.path, transcript.path],
                     ["--validate-captions", transcript.path, dir.path],
                     ["--validate-coaching", transcript.path, badRoles.path]] {
            XCTAssertThrowsError(try TranscriptValidation.run(args))
        }
    }
}
