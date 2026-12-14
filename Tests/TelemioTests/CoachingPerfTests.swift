import Foundation
import XCTest
@testable import Telemio

/// Controlled software measurements. This suite does not access cameras, media or microphones.
final class CoachingPerfTests: XCTestCase {
    private func inspect(_ f: SyncFixture) throws -> MouthSynchronization.Assessment {
        var matcher = try MouthSynchronization(window: .init(start: 0, end: f.line.end), audio: f.audio[...])
        for frame in f.video { matcher.observe(frame, cut: false) }
        return matcher.assessment()
    }

    private func attribute(_ f: SyncFixture) -> Int? {
        ReactionAttribution.suggestedTrack(for: f.line, lines: [f.line], frames: f.video,
                                           audio: f.audio, epoch: 1)
    }

    func testGalleryMatchingCoversEveryLagAndBinBoundary() throws {
        for lag in -3...3 {
            let f = SyncFixture(tracks: 16, bins: 81, lag: lag)
            let evidence = try inspect(f)
            let chosen = try XCTUnwrap(evidence.suggestion)
            XCTAssertEqual(chosen.track, f.target)
            XCTAssertEqual(chosen.score, 1, accuracy: 1e-12)
            XCTAssertEqual(chosen.lagMS, 100 * lag)
            XCTAssertEqual(chosen.pairedBins, 81 - abs(lag))
            XCTAssertEqual(evidence.ranked.map(\.track), [f.target])
            XCTAssertEqual(evidence.pitchedBins, 81)
            XCTAssertEqual(attribute(f), f.target)
        }
        let sparse = SyncFixture(tracks: 8, bins: 80, variation: .sparse)
        let sparseMatch = try XCTUnwrap(inspect(sparse).suggestion)
        XCTAssertEqual(sparseMatch.pairedBins, 75)
        XCTAssertEqual(sparseMatch.track, 8)

        // 81 bins need 65 usable samples. A floor instead of a ceiling would accept 64.
        var f = SyncFixture(tracks: 2, bins: 81)
        for i in 0..<16 { f.audio[i].flags = [.clipped] }
        let edge = try inspect(f)
        XCTAssertEqual(edge.suggestion?.pairedBins, 65)
        f.audio[16].flags = [.clipped]
        XCTAssertEqual(try inspect(f).refusal, .missingAudio)
    }

    func testAbstainsForCompetitionDiscontinuityAndUnsupportedInputs() throws {
        let f = SyncFixture(tracks: 32, variation: .tie)
        let tie = try inspect(f)
        XCTAssertEqual(tie.ranked.map(\.track), [1, 32])
        XCTAssertEqual(tie.refusal, .ambiguous)
        XCTAssertNil(attribute(f))
        for variant: SyncFixture.Variation in [.weak, .lowCoverage, .gap, .duplicate, .muted, .lowQuality, .overlap] {
            XCTAssertNil(attribute(SyncFixture(tracks: 12, variation: variant)), "\(variant)")
        }
        let over = SyncFixture(tracks: 33)
        XCTAssertEqual(try inspect(over).refusal, .discontinuous)
        XCTAssertNil(attribute(over))
    }

    func testLargeTrackIDsAndDuplicateAbstention() throws {
        for first in [1, 64, 65, Int.max - 2] {
            let f = SyncFixture(tracks: 3, firstID: first)
            XCTAssertEqual(try inspect(f).suggestion?.track, first + 2)
            XCTAssertEqual(attribute(f), first + 2)
            let duplicate = SyncFixture(tracks: 3, variation: .duplicate, firstID: first)
            XCTAssertEqual(try inspect(duplicate).refusal, .discontinuous)
            XCTAssertNil(attribute(duplicate))
        }
        let invalid = SyncFixture(tracks: 2, firstID: 0)
        XCTAssertEqual(try inspect(invalid).refusal, .discontinuous)
        XCTAssertNil(attribute(invalid))
    }

    /// Run under -c release, with no other performance trials running. Report
    /// only an aggregate median. Shared runners must not enforce an absolute time.
    func testGalleryAttributionBenchmark() {
        let f = SyncFixture(tracks: 16, lag: 1, variation: .movingGallery)
        let loops = 5
        XCTAssertEqual(attribute(f), f.target)
        var samples = [Double]()
        for _ in 0..<7 {
            var hits = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<loops { if attribute(f) == f.target { hits += 1 } }
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / Double(loops * 1_000_000))
            XCTAssertEqual(hits, loops)
        }
        print(String(format: "16-track, 8s synthetic turn, median %.3f ms", samples.sorted()[3]))
    }
}

private struct SyncFixture {
    enum Variation {
        case normal, movingGallery, tie, weak, lowCoverage, gap, overlap, duplicate, muted, sparse, lowQuality
    }
    let line: TranscriptLine
    var audio: [VoicePoint]
    let video: [AnalysisFrame]
    let target: Int

    init(tracks: Int, bins: Int = 80, lag: Int = 0, variation: Variation = .normal,
         seed: UInt64 = 1, firstID: Int = 1) {
        line = TranscriptLine(start: 0, end: Double(bins) / 10, speaker: "", text: "Example")
        // The same pulse train must be reproducible across processes.
        var state = seed
        let pulse = (0..<bins).map { _ -> Double in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 63 == 0 ? 0.0 : 1.0
        }
        audio = pulse.enumerated().map { i, x in
            let flags: VoicePoint.Flags = variation == .lowCoverage && i % 3 == 1 ? [.clipped] : []
            return VoicePoint(time: Double(i + 1) / 10, pitchHz: variation == .muted ? nil : 140,
                              levelDB: x == 0 ? -52 : -17, flags: flags, source: .application)
        }
        let chosen = tracks - 1
        target = chosen + firstID
        var frames = [AnalysisFrame]()
        for i in 0..<(bins * 3) {
            let bin = i / 3, row = bin - lag
            let gap = pulse.indices.contains(row) ? 0.25 + 9.5 * pulse[row] : 1.0
            var faces = [FaceSample]()
            for j in 0..<tracks {
                let moving = variation != .weak && (j == chosen || (variation == .tie && j == 0))
                let place = variation == .overlap && j == 0 && i == bins ? chosen : j
                let box = CGRect(x: Double(place % 8) / 8, y: Double(place / 8) / 4,
                                 width: 0.1, height: 0.2)
                let omitted = variation == .sparse && j == chosen && bin % 17 == 0
                let quality = variation == .lowQuality && j == 0 ? 0.1 : 0.9
                // Keep distractors moving without phase-locking their mouths to the audio.
                let distractor = variation == .movingGallery ? Double((bin * (j + 7) + j * j) % 23) * 0.25 : 0.2
                let value = moving ? gap : distractor
                faces.append(FaceSample(id: j + firstID, box: box, points: [.zero], quality: quality,
                                        brow: nil, eye: nil, mouth: nil,
                                        dynamics: FaceDynamics(lipGap: omitted ? nil : value)))
            }
            if variation == .duplicate && i == bins { faces.append(faces[0]) }
            let epoch: UInt64 = variation == .gap && i >= bins ? 2 : 1
            frames.append(AnalysisFrame(time: (Double(i) + 0.5) / 30, faces: faces, sourceEpoch: epoch))
        }
        video = frames
    }
}
