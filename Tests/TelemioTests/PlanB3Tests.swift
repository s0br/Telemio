import Foundation
import XCTest
@testable import Telemio

final class PlanB3Tests: XCTestCase {
    private func pitched(_ index: Int) -> VoicePoint {
        VoicePoint(time: Double(index) / 10, pitchHz: 180, levelDB: -18, jitterPercent: 0.5,
                   shimmerPercent: 1.1, harmonicityDB: 23, spectrum: [Float](repeating: -18, count: 12),
                   source: .file(track: 0))
    }

    func testInputProvenanceAndIndependentQualityCounts() throws {
        var samples = (1...8).map(pitched)
        samples[0].flags = [.invalid, .digitalSilence]
        samples[1].flags = .clipped
        samples[2].jitterPercent = .nan
        samples[3].harmonicityDB = .infinity
        samples[4].shimmerPercent = -1
        samples[5].shimmerPercent = nil
        XCTAssertNil(samples[0].quiet(below: -45))
        XCTAssertNil(samples[1].quiet(below: -45))
        let report = AcousticReport.build(points: samples, lines: [], through: 2)
        XCTAssertEqual(report.source, .file(track: 0))
        XCTAssertEqual(report.pitchWindows, 6)
        XCTAssertEqual(report.rejectedWindows, 2)
        XCTAssertEqual(report.jitterWindows, 5)
        XCTAssertEqual(report.shimmerWindows, 4)
        XCTAssertEqual(report.harmonicityWindows, 5)
        XCTAssertEqual(report.qualityWindows, 3)
        XCTAssertEqual(report.shimmerPercent, 1.1)
        XCTAssertEqual(report.jitterPercent, 0.5)
        XCTAssertEqual(report.harmonicityDB, 23)
        XCTAssertTrue(report.qualitySummary.contains("shimmer 4"))
        for input in [VoicePoint.Source.file(track: 1), .application, .microphone] {
            samples[7].source = input
            let mixed = AcousticReport.build(points: samples, lines: [], through: 2)
            XCTAssertTrue(mixed.conflictingSources)
            XCTAssertNil(mixed.pitchMedian)
            XCTAssertTrue(mixed.qualitySummary.contains("Multiple inputs"))
            XCTAssertTrue(AcousticTurns.analyze(samples).isEmpty)
        }
    }

    func testNestedOverlapMasksTrainingButAdjacentCuesDoNotCountAsOverlap() throws {
        let points = (1...30).map(pitched)
        let lines = [TranscriptLine(start: 0, end: 2, speaker: "A", text: "Main"),
                     TranscriptLine(start: 0.45, end: 0.65, speaker: "B", text: "Yes"),
                     TranscriptLine(start: 0.54, end: 0.85, speaker: "C", text: "Okay"),
                     TranscriptLine(start: 2, end: 2.43, speaker: "B", text: "Again"),
                     TranscriptLine(start: 2.43, end: 3, speaker: "C", text: "Go")]
        let report = AcousticReport.build(points: points, lines: lines, through: 3)
        XCTAssertEqual(report.captionOverlaps, [0.45..<0.85])
        XCTAssertEqual(report.overlappingWindows, 5)
        XCTAssertEqual(try XCTUnwrap(report.speakers.first { $0.label == "A" }).exclusiveWindows, 15)
        XCTAssertEqual(try XCTUnwrap(report.speakers.first { $0.label == "B" }).exclusiveWindows, 4)
        XCTAssertEqual(try XCTUnwrap(report.speakers.first { $0.label == "C" }).exclusiveWindows, 5)
        XCTAssertFalse(report.turns.isEmpty)
        XCTAssertTrue(report.turns.allSatisfy { $0.end <= 0.4 || $0.start >= 0.899999 })
        let partial = AcousticReport.build(points: points, lines: lines, through: 0.6)
        XCTAssertEqual(partial.captionOverlaps, [0.45..<0.6])
        XCTAssertTrue(partial.speakers.isEmpty)
    }

    func testClippedAndMissingWindowsBreakTurnsAndProposals() throws {
        var points = (1...11).map(pitched)
        points[0].activeStart = 0.036
        points[5].flags = .clipped
        points[10].activeEnd = 1.087
        let turns = AcousticTurns.analyze(points)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(try XCTUnwrap(turns.first?.start), 0.036, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(turns.last?.end), 1.087, accuracy: 1e-6)
        XCTAssertTrue(AcousticTurns.analyze(points + [pitched(7)]).isEmpty)
        let proposed = AcousticTurns.propose(
            lines: [.init(start: 0, end: 2, speaker: "", text: "Mixed turn")],
            turns: [.init(start: 0, end: 0.8, cluster: 1, confidence: 0.9),
                    .init(start: 1.1, end: 2, cluster: 1, confidence: 0.9)], names: [1: "Lee"])
        XCTAssertEqual(proposed.first?.speaker, "")
    }

    func testOriginalAndFallbackPlayableIntervalsAndFractionalPriming() {
        let source = [0.25..<0.6, 1.0..<1.5]
        let decode = [0.0..<0.35, 0.5..<1.8]
        XCTAssertEqual(AudioReader.intersectEdits(decode, source), [0.25..<0.35, 0.5..<0.6, 1.0..<1.5])
        XCTAssertEqual(AudioReader.intersectEdits(nil, source), source)
        XCTAssertEqual(AudioReader.intersectEdits(decode, nil), decode)
        XCTAssertEqual(AudioReader.intersectEdits(decode, []), [])
        XCTAssertTrue(AudioReader.clipFrameRanges(pts: .nan, count: 100, rate: 16_000, to: nil).isEmpty)
        XCTAssertTrue(AudioReader.clipFrameRanges(pts: 0, count: 100, rate: .infinity, to: nil).isEmpty)
        let range: Range<Double> = (0.2 / 16_000)..<(9.2 / 16_000)
        XCTAssertEqual(AudioReader.clipFrameRanges(pts: 0, count: 100, rate: 16_000, to: [range]), [1..<10])
        XCTAssertEqual(AudioReader.clipFrameRanges(pts: -0.03, count: 800, rate: 16_000, to: [0..<1]), [480..<800])
    }

    func testAccumulatingDriftDoesNotBridgePartialWindows() throws {
        let engine = VoiceEngine(source: .microphone)
        let packet = [Float](repeating: 0, count: 400)
        for i in 0..<8 {
            XCTAssertTrue(engine.push(packet, at: Double(i) * 0.0261).isEmpty)
        }
        var burst = [Float](repeating: 0, count: 1_600)
        for i in 400..<1_600 {
            burst[i] = Float(0.35 * sin(2 * Double.pi * 200 * Double(i) / 16_000))
        }
        let point = try XCTUnwrap(engine.push(burst, at: 1).first)
        XCTAssertEqual(point.source, .microphone)
        XCTAssertEqual(point.time, 1.1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point.activeStart), 1.025, accuracy: 0.0011)
        XCTAssertEqual(try XCTUnwrap(point.usablePitch), 200, accuracy: 2)
        XCTAssertFalse(point.follows(pitched(10)))
    }

    func testExactThirtyTwoSecondClockWithJitteredPacketTimestamps() throws {
        let engine = VoiceEngine(source: .application)
        var points: [VoicePoint] = []
        let packet = (0..<800).map { i in Float(0.3 * sin(Double(i) * Double.pi / 40)) }
        for i in 0..<640 {
            let jitter = i == 0 ? 0 : (i.isMultiple(of: 2) ? 0.0009 : -0.0009)
            points += engine.push(packet, at: Double(i) * 0.05 + jitter)
        }
        XCTAssertEqual(points.count, 320)
        XCTAssertTrue(points.allSatisfy { $0.source == .application })
        for (i, p) in points.enumerated() {
            XCTAssertEqual(p.time, Double(i + 1) / 10, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(p.usablePitch), 200, accuracy: 2)
        }
    }
}
