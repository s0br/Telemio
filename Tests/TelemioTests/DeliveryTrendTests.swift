import XCTest
@testable import Telemio

final class DeliveryTrendTests: XCTestCase {
    private typealias Pattern = (period: Int, semitones: Double)
    private let base: Pattern = (5, 5)
    private let changed: Pattern = (3, 2)
    private let none = DeliveryTrend.Report(fasterPercent: nil, narrowerPercent: nil)
    private let both = DeliveryTrend.Report(fasterPercent: 67, narrowerPercent: 60)

    /// Each entry is five seconds of pitched audio, with a trough once per
    /// period and a known pitch ratio independent of the energy envelope.
    private func mic(_ windows: [Pattern]) -> [VoicePoint] {
        (0..<(windows.count * 50)).map { i in
            let pattern = windows[i / 50]
            let hz = i.isMultiple(of: 2) ? 140 : 140 * exp2(pattern.semitones / 12)
            return VoicePoint(time: Double(i + 1) / 10, pitchHz: hz,
                              levelDB: i.isMultiple(of: pattern.period) ? -30 : -18, source: .microphone)
        }
    }

    private func report(_ points: [VoicePoint]) -> DeliveryTrend.Report {
        DeliveryTrend.analyze(mic: points, at: points.last?.time ?? 0)
    }

    func testPercentagesAreIndependentAndUseTheSmallerPersistentChange() {
        let reference = [base, base, base]
        XCTAssertEqual(report(mic(reference + [changed, changed])), both)
        XCTAssertEqual(report(mic(reference + [(3, 5), (3, 5)])),
                       .init(fasterPercent: 67, narrowerPercent: nil))
        XCTAssertEqual(report(mic(reference + [(5, 2), (5, 2)])),
                       .init(fasterPercent: nil, narrowerPercent: 60))
        XCTAssertEqual(report(mic(reference + [changed, (2, 3)])),
                       .init(fasterPercent: 67, narrowerPercent: 40))
    }

    func testVoicedBurstsAlsoWorkAcrossShortObservedQuietTroughs() {
        var points = mic([base, base, base, changed, changed])
        for i in points.indices where points[i].levelDB == -30 {
            points[i] = .init(time: points[i].time, pitchHz: nil, levelDB: nil,
                              flags: .digitalSilence, source: .microphone)
        }
        XCTAssertEqual(report(points), both)
    }

    func testSpeakingMoreLoudlyAndContinuouslyAtHigherPitchDoesNotTrigger() {
        var points = mic(Array(repeating: base, count: 5))
        for i in points.indices {
            let p = points[i]
            if i >= 150 {
                points[i] = .init(time: p.time, pitchHz: p.pitchHz.map { $0 * 1.2 },
                                  levelDB: p.levelDB.map { $0 + 8 }, source: .microphone)
            } else if i % 50 >= 35 {
                points[i] = .init(time: p.time, pitchHz: nil, levelDB: -60, source: .microphone)
            }
        }
        XCTAssertEqual(report(points), none)
    }

    func testInsufficientSmallTemporaryAndInconsistentChangesAreSuppressed() {
        XCTAssertEqual(report(mic([base, base, changed, changed])), none)
        XCTAssertEqual(report(mic([base, base, base, base, changed])), none)
        XCTAssertEqual(report(mic([base, base, base, changed, base])), none)
        XCTAssertEqual(report(mic([base, base, base, (4, 4), (4, 4)])), none)
        XCTAssertEqual(report(mic([(3, 2), base, (8, 8), changed, changed])), none)
        XCTAssertEqual(report(mic([(5, 1.5), (5, 1.5), (5, 1.5), (5, 0), (5, 0)])), none)
    }

    func testCausalCutoffStalenessAndNonfiniteClock() {
        var points = mic([base, base, base, changed, changed, base])
        points[250].source = .application
        XCTAssertEqual(DeliveryTrend.analyze(mic: points, at: 24.99), none)
        XCTAssertEqual(DeliveryTrend.analyze(mic: points, at: 25), both)
        XCTAssertEqual(DeliveryTrend.analyze(mic: points, at: .nan), none)
        XCTAssertEqual(DeliveryTrend.analyze(mic: Array(points.prefix(250)), at: 25.31), none)
    }

    func testReferenceIsBoundedToTwoMinutesAndCanHaveQuietGaps() {
        let old = Array(repeating: changed, count: 30)
        let recent = Array(repeating: base, count: 22) + [changed, changed]
        var points = mic(old + recent)
        XCTAssertEqual(report(points), both)
        for i in (points.count - 300)..<(points.count - 200) {
            points[i] = .init(time: points[i].time, pitchHz: nil, levelDB: nil,
                              flags: .digitalSilence, source: .microphone)
        }
        XCTAssertEqual(report(points), both)
    }

    func testDiscontinuityCorruptionAndOtherSourcesBreakHistory() {
        let points = mic([base, base, base, base, changed, changed])
        var gap = points
        gap.remove(at: 215)
        XCTAssertEqual(report(gap), none)
        var duplicate = points
        duplicate.insert(points[100], at: 100)
        XCTAssertEqual(report(duplicate), none)
        for source in [VoicePoint.Source.application, .unspecified, .file(track: 0)] {
            var mixed = points
            mixed[123].source = source
            XCTAssertEqual(report(mixed), none)
        }
        for flag in [VoicePoint.Flags.invalid, .clipped] {
            var corrupt = points
            corrupt[211].flags = flag
            XCTAssertEqual(report(corrupt), none)
        }
        for level in [Double.nan, .infinity, 1, nil] {
            var corrupt = points
            corrupt[211] = .init(time: points[211].time, pitchHz: 160, levelDB: level, source: .microphone)
            XCTAssertEqual(report(corrupt), none)
        }
    }

    func testQuietUnvoicedAndStaleReferenceCannotServeAsEvidence() {
        let points = mic([base, base, base, base, base, base, base, changed, changed])
        let rejected: [(Double?, Double)] = [(nil, -18), (140, -46), (.nan, -18), (401, -18)]
        for range in [150..<350, 350..<390, 445..<450] {
            for (pitch, level) in rejected {
                var weak = points
                for i in range {
                    weak[i] = .init(time: points[i].time, pitchHz: pitch, levelDB: level, source: .microphone)
                }
                XCTAssertEqual(report(weak), none)
            }
        }
    }

    func testSteadyToneAbstainsWhileFlatPitchWithVoicedBurstsIsMeasurable() {
        XCTAssertEqual(report(mic([base, base, base, (1, 0), (1, 0)])), none)
        XCTAssertEqual(report(mic([base, base, base, (5, 0), (5, 0)])),
                       .init(fasterPercent: nil, narrowerPercent: 100))
    }

    func testSinglePitchOutlierIsTrimmedButRepeatedOctaveErrorsAreRejected() {
        var points = mic([base, base, base, changed, changed])
        for i in 201...209 {
            points[i] = .init(time: points[i].time, pitchHz: 350, levelDB: points[i].levelDB,
                              source: .microphone)
            if i == 201 { XCTAssertEqual(report(points), both) }
        }
        XCTAssertEqual(report(points), none)
    }
}
