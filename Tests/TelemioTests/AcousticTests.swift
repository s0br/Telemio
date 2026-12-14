import XCTest
@testable import Telemio

final class AcousticTests: XCTestCase {
    private func signal(_ hz: Double, seconds: Double = 1, strong: Int = 3) -> [Float] {
        (0..<Int(seconds * 16_000)).map { sample in
            let phase = 2 * Double.pi * hz * Double(sample) / 16_000
            let x = sin(phase) + 0.65 * sin(phase * Double(strong)) + 0.35 * sin(phase * Double(strong + 3))
            return Float(0.33 * x)
        }
    }

    func testStablePeriodAndSpectralInput() throws {
        let points = VoiceEngine().push(signal(160), at: 0)
        let first = try XCTUnwrap(points.first)
        XCTAssertEqual(try XCTUnwrap(first.pitchHz), 160, accuracy: 0.1)
        XCTAssertLessThan(try XCTUnwrap(first.jitterPercent), 0.02)
        XCTAssertLessThan(try XCTUnwrap(first.shimmerPercent), 0.02)
        XCTAssertGreaterThan(try XCTUnwrap(first.harmonicityDB), 25)
        XCTAssertEqual(try XCTUnwrap(first.spectrum).count, 12)
        var clipped = signal(160, seconds: 0.1)
        clipped[100] = 1.0
        let rejected = try XCTUnwrap(VoiceEngine().push(clipped, at: 0).first)
        XCTAssertNotNil(rejected.pitchHz)
        XCTAssertNil(rejected.jitterPercent)
        XCTAssertNil(rejected.shimmerPercent)
        XCTAssertNil(rejected.harmonicityDB)
        XCTAssertNil(rejected.spectrum)
    }

    func testSeparatesRepeatedDifferentSpectraAndDoesNotUseNames() throws {
        let engine = VoiceEngine()
        var points: [VoicePoint] = []
        for i in 0..<8 {
            let samples = i.isMultiple(of: 2) ? signal(120, strong: 3) : signal(218, strong: 10)
            points += engine.push(samples, at: Double(i) * 2)
        }
        let turns = AcousticTurns.analyze(points)
        XCTAssertEqual(turns.count, 8)
        XCTAssertEqual(turns.compactMap(\.cluster), [1,2,1,2,1,2,1,2])
        XCTAssertTrue(turns.allSatisfy { ($0.confidence ?? 0) > 0.43 })
        XCTAssertEqual(try XCTUnwrap(turns.last?.end), 15, accuracy: 0.001)
        let limited = AcousticReport.build(points: points, lines: [], through: 1)
        XCTAssertEqual(limited.turns.count, 1)
        XCTAssertNil(limited.turns.first?.cluster)
        XCTAssertEqual(limited.pointsCount, 10)
    }

    func testAbstainsOnMissingSpectraAndDoesNotInventSecondVoiceFromPitch() {
        var points: [VoicePoint] = []
        for i in 0..<6 {
            for j in 1...10 {
                let t = Double(i) * 2 + Double(j) / 10
                points.append(VoicePoint(time: t, pitchHz: i.isMultiple(of: 2) ? 110 : 170, levelDB: -23))
            }
        }
        XCTAssertTrue(AcousticTurns.analyze(points).isEmpty)
        for i in points.indices { points[i].spectrum = [Float](repeating: -20, count: 12) }
        XCTAssertLessThanOrEqual(Set(AcousticTurns.analyze(points).compactMap(\.cluster)).count, 1)
    }

    func testProposalsOmitExistingLabelsConflictsUnknownAndOverlappingCues() {
        var cues = [TranscriptLine]()
        for i in 0..<5 {
            let start = Double(i)
            let speaker = i == 1 ? "Already" : ""
            cues.append(TranscriptLine(start: start, end: start + 1, speaker: speaker, text: "line \(i)"))
        }
        cues.append(TranscriptLine(start: 4.8, end: 5.9, speaker: "", text: "overlap"))
        let turns = [AcousticTurn(start: 0, end: 2.8, cluster: 1, confidence: 0.8),
                     AcousticTurn(start: 2.8, end: 3, cluster: 2, confidence: 0.9),
                     AcousticTurn(start: 3, end: 4, cluster: 2, confidence: 0.3),
                     AcousticTurn(start: 4, end: 6, cluster: 1, confidence: 0.8)]
        let labels = AcousticTurns.propose(lines: cues, turns: turns, names: [1: " Pat ", 2: "Jo"])
        XCTAssertEqual(labels.map(\.speaker), ["Pat", "Already", "", "", "", ""])
        XCTAssertEqual(labels.map(\.text), cues.map(\.text))
        XCTAssertEqual(labels.map(\.start), cues.map(\.start))
        XCTAssertEqual(labels.map(\.end), cues.map(\.end))
    }

    func testCaptionMetricsExcludeOverlappingWindowsAndFutureCues() throws {
        let cues = [TranscriptLine(start: 0, end: 4, speaker: "A", text: "Um hello hello there"),
                    TranscriptLine(start: 3, end: 5, speaker: "B", text: "Hi"),
                    TranscriptLine(start: 6, end: 10, speaker: "A", text: "I mean I can come back at four"),
                    TranscriptLine(start: 11, end: 12, speaker: "C", text: "Later")]
        let points = (1...120).map { i in
            VoicePoint(time: Double(i) / 10, pitchHz: (31...40).contains(i) ? 300 : 140, levelDB: -30)
        }
        let report = AcousticReport.build(points: points, lines: cues, through: 10.5)
        let a = try XCTUnwrap(report.speakers.first)
        XCTAssertEqual(report.speakers.map(\.label), ["A","B"])
        XCTAssertEqual(a.seconds, 8)
        XCTAssertEqual(a.pitchHz, 140)
        XCTAssertEqual(a.pitchSD, 0)
        XCTAssertEqual(a.rateChangeWPM, 60)
        XCTAssertEqual(a.wordsPerMinute, 90)
        XCTAssertEqual(a.responseDelay, 1)
        XCTAssertEqual(a.fillers, 1)
        XCTAssertEqual(a.repetitions, 1)
        XCTAssertEqual(a.restarts, 1)
        XCTAssertTrue(report.moments.contains { $0.detail.contains("Caption overlap") })
        XCTAssertTrue(report.moments.contains { $0.detail.contains("Caption handoff") })
        XCTAssertTrue(report.moments.contains { $0.detail.contains("Mix  pitch") })
        XCTAssertTrue(a.changes.isEmpty)
    }

    func testMissingOrCorruptWindowSeparatesTurnsEvenForTheSameGroup() throws {
        func pitched(_ i: Int) -> VoicePoint {
            VoicePoint(time: Double(i) / 10, pitchHz: 150, levelDB: -25,
                       spectrum: [Float](repeating: -20, count: 12))
        }
        let short = AcousticTurns.analyze([1, 2, 3, 5, 6, 7].map(pitched))
        XCTAssertEqual(short.count, 2)
        XCTAssertTrue(short.allSatisfy { $0.cluster == nil })
        XCTAssertEqual(try XCTUnwrap(short.first).end, 0.3, accuracy: 1e-7)
        XCTAssertEqual(try XCTUnwrap(short.last).start, 0.4, accuracy: 1e-7)

        // Three matching segments provide enough data for a shared cluster.
        var points = (1...17).filter { $0 != 6 }.map(pitched)
        let index = try XCTUnwrap(points.firstIndex { $0.time == 1.2 })
        points[index] = VoicePoint(time: 1.2, pitchHz: nil, levelDB: nil, flags: [.invalid])
        let turns = AcousticTurns.analyze(points)
        XCTAssertEqual(turns.compactMap(\.cluster), [1, 1, 1])
        XCTAssertEqual(turns.reduce(0.0) { $0 + $1.end - $1.start }, 1.5, accuracy: 1e-7)
        XCTAssertEqual(AcousticTurns.analyze((1...30).map(pitched)).count, 1)
    }

    func testPitchShiftRequiresBaselineAfterDropout() {
        let cue = TranscriptLine(start: 0, end: 6, speaker: "A", text: "A continuous cue")
        let before = (1...10).map { VoicePoint(time: Double($0) / 10, pitchHz: 100, levelDB: -24) }
        func report(after offset: Double) -> AcousticReport {
            let after = (1...3).map { VoicePoint(time: offset + Double($0) / 10, pitchHz: 200, levelDB: -24) }
            return AcousticReport.build(points: before + after, lines: [cue], through: 6)
        }
        XCTAssertTrue(report(after: 5).moments.isEmpty)
        XCTAssertEqual(report(after: 1).speakers.first?.changes.count, 1)
        XCTAssertTrue(report(after: 1).moments.contains { $0.detail.hasPrefix("Mix  pitch") })
    }

    func testUnfinishedCueMasksOverlapWithoutAddingWordsOrLabels() throws {
        let lines = [TranscriptLine(start: 0, end: 2, speaker: "A", text: "Completed"),
                     TranscriptLine(start: 1, end: 3, speaker: "B", text: "In progress"),
                     TranscriptLine(start: 2, end: 4, speaker: "C", text: "Later")]
        let points = (1...20).map {
            VoicePoint(time: Double($0) / 10, pitchHz: $0 <= 10 ? 120 : 240, levelDB: -22)
        }
        let report = AcousticReport.build(points: points, lines: lines, through: 2)
        XCTAssertEqual(report.overlappingWindows, 10)
        XCTAssertEqual(report.speakers.map(\.label), ["A"])
        let speaker = try XCTUnwrap(report.speakers.first)
        XCTAssertEqual(speaker.words, 1)
        XCTAssertEqual(speaker.exclusiveWindows, 10)
        XCTAssertTrue(speaker.hasCaptionOverlap)
        XCTAssertEqual(speaker.pitchHz, 120)
    }

    func testAudioGapIsNotSilence() {
        let values = (1...17).map { i in
            VoicePoint(time: Double(i) / 10, pitchHz: nil, levelDB: i <= 6 ? -60 : (i == 7 ? -20 : nil))
        }
        let report = AcousticReport.build(points: values, lines: [], through: 3)
        XCTAssertEqual(report.moments.count, 1)
        XCTAssertEqual(report.moments.first?.time, 0)
        XCTAssertNil(report.jitterPercent)
        XCTAssertNil(report.pitchMedian)
        XCTAssertTrue(report.turns.isEmpty)
    }
}
