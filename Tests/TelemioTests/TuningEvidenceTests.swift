import XCTest
import QuartzCore
@testable import Telemio

/// Timings use reproducible, deliberately synthetic inputs. They are diagnostics
/// for relative costs only. No wall-clock speed or device accuracy assertion.
final class TuningEvidenceTests: XCTestCase {
    private let extended = ProcessInfo.processInfo.environment["TELEMIO_PROFILE"] == "1"

    private func time(_ name: String, runs: Int, work: () throws -> Int) rethrows {
        var ms = [Double](), result = 0
        for _ in 0..<runs {
            let start = CACurrentMediaTime()
            result = try work()
            ms.append((CACurrentMediaTime() - start) * 1000)
        }
        XCTAssertGreaterThan(result, 0)
        if let samples = RecordingMeasurements.Times(ms) {
            print("TELEMIO_TIMING stage=\(name) n=\(samples.count) units=\(result) mean=\(samples.mean) p50=\(samples.p50) p95=\(samples.p95) max=\(samples.max)")
        }
    }

    func testIndexedParticipantWindows() {
        let history = ParticipantHistory()
        defer { history.close() }
        let faces = (1...7).map { id in
            FaceSample(id: id, box: CGRect(x: 0.1 * Double(id), y: 0.1, width: 0.1, height: 0.15),
                       points: [], quality: 0, brow: nil, eye: nil, mouth: nil)
        }
        let seconds = extended ? 240 : 12
        var offset = 0
        time("index-7x25", runs: seconds) {
            let batch = (0..<25).map { AnalysisFrame(time: Double(offset + $0) / 25, faces: faces) }
            history.append(batch)
            offset += batch.count
            return batch.count * faces.count
        }
        for span in [10, 30, 120] {
            var i = 0
            time("chart-\(span)s", runs: extended ? 300 : 5) {
                let t = Double(seconds) - 0.04 * Double(i % 200 + 1)
                let window = history.window(track: i % 7 + 1, at: t, seconds: Double(span), columns: 276)
                i += 1
                return window.segments(for: .width).reduce(0) { $0 + $1.count }
            }
        }
    }

    func testTimestampedTextAndDurableDecisions() throws {
        let count = extended ? 500 : 12
        let lines: [TranscriptLine] = (0..<count).map { (i: Int) -> TranscriptLine in
            let start = Double(i * 2)
            let text = i.isMultiple(of: 2) ? "I'm frustrated with setup." : "I'm interested in setup."
            return TranscriptLine(start: start, end: start + 1, speaker: "QA", text: text)
        }
        var cues = [ReactionEvent]()
        time("extract", runs: extended ? 6 : 2) {
            cues = ReactionExtractor.events(in: lines)
            return cues.count
        }
        XCTAssertEqual(cues.count, count)
        for i in cues.indices { cues[i].decision = .accepted }
        let review = ReactionReview(edits: cues)
        time("resolve", runs: extended ? 12 : 2) {
            ReactionTimeline.visible(suggestions: [], review: review, lines: lines, through: .infinity).count
        }
        time("transitions", runs: extended ? 12 : 2) {
            ReactionTimeline.transitions(in: cues, lines: lines).count
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ParticipantStore.testing(directory: root)
        try time("save-read", runs: extended ? 8 : 1) {
            let id = try store.stage(review, source: "qa")
            let rows = try store.read(source: "qa", generation: id)
            XCTAssertEqual(rows, review)
            return rows.edits.count
        }
    }

    func testContiguousVoiceWindows() {
        let samples = (0..<16000).map { Float(0.27 * sin(Double($0) * 2 * .pi * 184 / 16000)) }
        let engine = VoiceEngine()
        var index = 0
        time("voice-1s", runs: extended ? 120 : 3) {
            let points = engine.push(samples, at: Double(index))
            index += 1
            return points.count
        }
    }
}
