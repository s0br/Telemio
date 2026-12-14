import Foundation
import XCTest
@testable import Telemio

final class TranscriptEdgeReviewTests: XCTestCase {
    private typealias Object = [String: Any]

    private func run(_ command: String, _ first: String, _ second: String) throws -> Object {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("private-edge-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try [first, second].enumerated().map { i, value -> String in
            let url = directory.appendingPathComponent("fixture-\(i).json")
            try Data(value.utf8).write(to: url)
            return url.path
        }
        let data = try TranscriptValidation.run([command] + files)
        let text = String(decoding: data, as: UTF8.self)
        for term in ["private-edge-", "PrivateSpeaker", "sensitive", "fixture-0", "fixture-1"] {
            XCTAssertFalse(text.contains(term), "Unexpected reference material in output")
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    func testWordingCommandSeparatesCorrectionsFromExpressedLabels() throws {
        let transcript = """
        {"timeBase":"media","segments":[
          {"s":0,"e":1,"sp":"PrivateSpeaker","t":"I am curious about setup."},
          {"s":2,"e":3,"sp":"PrivateSpeaker","t":"A sensitive topic."}
        ]}
        """
        let labels = """
        {"schemaVersion":1,"labelProvenance":"independent_human_dual_blind",
         "wording":[{"turn":0,"labels":["curious"]},{"turn":1,"labels":["interested"]}],
         "accepted":[{"turn":1,"labels":["interested"]}]}
        """
        let output = try run("--validate-wording", transcript, labels)
        XCTAssertEqual(output["kind"] as? String, "wordingValidation")
        XCTAssertEqual(output["realWorldStatus"] as? String, "REFERENCE_SUPPLIED")
        let raw = try XCTUnwrap(output["expressed"] as? Object)
        XCTAssertEqual(raw["matched"] as? Int, 1)
        XCTAssertEqual(raw["abstained"] as? Int, 1)
        XCTAssertEqual(raw["recall"] as? Double, 0.5)
        XCTAssertEqual(output["changedTurns"] as? Int, 1)
        XCTAssertEqual((output["accepted"] as? Object)?["recall"] as? Double, 1)
        XCTAssertThrowsError(try run("--validate-wording", transcript,
                                     labels.replacingOccurrences(of: #""turn":1"#, with: #""turn":0"#)))
    }

    func testLinkCommandCountsWrongTrackIndependentlyFromSpeaker() throws {
        let reference = """
        {"schemaVersion":1,"labelProvenance":"independent_human_dual_blind","toleranceSeconds":0.1,
         "links":[{"start":1,"end":2,"epoch":1,"speaker":3,"track":9}]}
        """
        let observed = """
        {"schemaVersion":1,"links":[{"start":1.08,"end":1.95,"epoch":1,"speaker":3,"track":8}]}
        """
        let result = try run("--validate-links", reference, observed)
        XCTAssertEqual(result["kind"] as? String, "linkValidation")
        XCTAssertEqual(result["realWorldStatus"] as? String, "REFERENCE_SUPPLIED")
        XCTAssertEqual((result["speakers"] as? Object)?["matched"] as? Int, 1)
        let links = try XCTUnwrap(result["links"] as? Object)
        XCTAssertEqual(links["matched"] as? Int, 0)
        XCTAssertEqual(links["extra"] as? Int, 1)
        XCTAssertEqual(links["missed"] as? Int, 1)
        XCTAssertEqual(links["abstained"] as? Int, 0)
        let diff = try XCTUnwrap((result["alignment"] as? [Object])?.first)
        XCTAssertEqual(try XCTUnwrap(diff["onsetDeltaMS"] as? Double), 80, accuracy: 0.001)
        XCTAssertNil(diff["track"])
        XCTAssertNil(diff["speaker"])
        XCTAssertThrowsError(try run("--validate-links", reference,
                                     observed.replacingOccurrences(of: #""speaker":3,"#, with: "")))
    }

    func testCaptionInsertionsIncludeUnmatchedLeadingWindowAndExtraWord() throws {
        let ref = TranscriptLine(start: 1, end: 3, speaker: "A", text: "one two three")
        let obs = [TranscriptLine(start: 0, end: 0.8, speaker: "B", text: "before"),
                   TranscriptLine(start: 1, end: 3, speaker: "A", text: "one extra two three")]
        let report = try TranscriptValidation.captions(reference: [ref], observed: obs)
        XCTAssertEqual(report.insertions, 2)
        XCTAssertEqual(report.wordErrors, 2)
        XCTAssertEqual(report.extraCues, 1)
        XCTAssertEqual(report.alignment.count, 2)
        XCTAssertNil(report.alignment.first?.reference)
        XCTAssertEqual(report.alignment.first?.observed, 0)
        XCTAssertEqual(report.alignment.last?.reference, 0)
        XCTAssertEqual(report.alignment.last?.observed, 1)
    }

    private func inspect(time: Double?, epoch: UInt64 = 9, end: Double = 4) -> SpeakerLinker.Inspection {
        let scope = SpeakerLinker.Scope(generation: UUID(), scan: UUID(), voice: UUID(), transcript: UUID(), track: 0)
        let line = TranscriptLine(start: 0, end: end, speaker: "A", text: "A short turn.")
        let store = RecordedFrameStore()
        if let time {
            let face = FaceSample(id: 4, box: CGRect(x: 0.25, y: 0.2, width: 0.2, height: 0.35),
                                  points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
            store.append([AnalysisFrame(time: time, faces: [face], sourceEpoch: epoch)])
        }
        return SpeakerLinker.inspect(scope: scope, line: line, lines: [line], prior: nil,
                                     frames: store, trace: VoiceTrace(), experimental: true)
    }

    func testMissingVideoAndInvalidSourceCannotOfferManualWitness() {
        let absent = inspect(time: nil)
        XCTAssertTrue(absent.warning?.contains("No usable video window") == true)
        let invalid = inspect(time: 0.5, epoch: 0)
        XCTAssertTrue(invalid.warning?.contains("Frame unavailable") == true)
        for item in [absent, invalid] {
            XCTAssertTrue(item.samples.isEmpty)
            XCTAssertNil(item.suggested)
            XCTAssertNil(item.change(to: nil))
        }
    }

    func testShortOrIncompleteVideoAllowsExactManualReviewOnly() throws {
        let short = inspect(time: 0.333331, end: 1.5)
        XCTAssertTrue(short.warning?.contains("2–12 seconds") == true)
        XCTAssertNil(short.assessment)
        let partial = inspect(time: 1.333331)
        XCTAssertTrue(partial.warning?.contains("Video coverage ends") == true)
        for item in [short, partial] {
            XCTAssertNil(item.suggested)
            let sample = try XCTUnwrap(item.samples.first)
            XCTAssertEqual(sample.track, 4)
            XCTAssertGreaterThan(sample.position, sample.time)
            XCTAssertLessThan(sample.position - sample.time, 1.0 / 60_000)
            XCTAssertEqual(item.change(to: sample)?.link?.sampleTime, sample.time)
        }
    }

    func testOverlappingReviewChainCannotSeedNextTransition() {
        func event(_ start: Double, _ end: Double, _ label: ReactionLabel) -> ReactionEvent {
            ReactionEvent(id: "cue-\(start)", start: start, end: end, label: label, topic: "setup",
                          evidence: .reviewer, anchor: nil, decision: .accepted, track: 7)
        }
        let cues = [event(1, 3, .curious), event(2, 4, .annoyed), event(3.5, 5, .frustrated),
                    event(4.75, 6, .bored), event(6, 7, .happy), event(8, 9, .interested)]
        let pairs = ReactionTimeline.transitions(in: cues, lines: [])
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs.first?.from.id, cues[4].id)
        XCTAssertEqual(pairs.first?.to.id, cues[5].id)
    }
}
