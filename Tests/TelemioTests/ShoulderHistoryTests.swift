import XCTest
@testable import Telemio

final class ShoulderHistoryTests: XCTestCase {
    private func frame(_ tick: Int, track: Int = 9, cached: Bool = false) -> AnalysisFrame {
        let time = Double(tick) / 5
        let elevation = 0.65 + 0.005 * sin(time * 2 * .pi * 17 / 60)
        let face = FaceSample(id: track, box: CGRect(x: 0.4, y: 0.2, width: 0.2, height: 0.3),
                              points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
        let pose = PostureSample(time: time, track: track,
                                 joints: [.leftShoulder: CGPoint(x: 0.65, y: elevation),
                                          .rightShoulder: CGPoint(x: 0.35, y: elevation)],
                                 size: CGSize(width: 1280, height: 720))!
        return AnalysisFrame(time: time + (cached ? 0.1 : 0), faces: [face], poses: [pose])
    }

    func testLiveAndReplayUseOnlyDistinctObservationsUpToPlayhead() throws {
        let frames = (0...200).flatMap { [frame($0), frame($0, cached: true)] }
        var history = ShoulderHistory()
        for f in frames { history.append(f) }
        let replay = try XCTUnwrap(ShoulderHistory.rate(in: frames, for: 9, at: 40.1))
        XCTAssertEqual(replay, 17, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(history.rate(for: 9, at: 40.1)), replay)
        XCTAssertNil(ShoulderHistory.rate(in: frames, for: 9, at: 23.9))
        XCTAssertNil(ShoulderHistory.rate(in: frames, for: 9, at: 41))
        XCTAssertNil(ShoulderHistory.rate(in: frames, for: 1, at: 40))
        XCTAssertNil(history.rate(for: 9, at: 41))
        // A missing pose clears the display immediately even if the face remains.
        let missing = AnalysisFrame(time: 40.2, faces: frame(201).faces)
        history.append(missing)
        XCTAssertNil(history.rate(for: 9, at: 40.2))
        XCTAssertNil(ShoulderHistory.rate(in: frames + [missing], for: 9, at: 40.2))
    }

    func testTrackSwitchAndBackwardsSeekDoNotPoolPeople() {
        let frames = (0...150).map { frame($0, track: $0 < 100 ? 9 : 27) }
        var history = ShoulderHistory()
        for f in frames { history.append(f) }
        XCTAssertNil(history.rate(for: 27, at: 30))
        XCTAssertNil(history.rate(for: 9, at: 30))
        XCTAssertNil(ShoulderHistory.rate(in: frames, for: 27, at: 30))
        for tick in 151...241 { history.append(frame(tick, track: 27)) }
        XCTAssertNotNil(history.rate(for: 27, at: 48.2))
        history.append(frame(90, track: 27))
        XCTAssertNil(history.rate(for: 27, at: 18))
    }
}

extension ShoulderHistoryTests {
    func testWindowAssessmentCountsOnlyFreshMeasurementsAndClearsOnLoss() throws {
        var history = ShoulderHistory()
        XCTAssertEqual(history.assessment(for: 9, at: 0).status, .missing)
        for tick in 0..<120 {
            history.append(frame(tick))
            history.append(frame(tick, cached: true))
        }
        XCTAssertEqual(history.assessment(for: 9, at: frame(119, cached: true).time).status, .insufficient)
        history.append(frame(120))
        let result = history.assessment(for: 9, at: 24)
        XCTAssertEqual(result.status, .measured)
        XCTAssertEqual(result.distinctObservations, 121)
        XCTAssertEqual(result.observedSeconds, 24)
        XCTAssertEqual(try XCTUnwrap(result.bilateralAgreement), 1, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(result.commonMotion), 0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(result.cyclesPerMinute), 17, accuracy: 0.5)
        XCTAssertNoThrow(try JSONEncoder().encode(result))
        XCTAssertEqual(history.assessment(for: 9, at: 24.6).status, .stale)
        history.append(frame(125))
        XCTAssertEqual(history.assessment(for: 9, at: 25).distinctObservations, 1)
    }

    func testOneObscuredOrAmbiguousFrameBreaksOnlyThatTracksContinuity() {
        for variant in 0..<3 {
            var history = ShoulderHistory()
            var frames: [AnalysisFrame] = []
            for tick in 0...125 {
                let a = frame(tick), b = frame(tick, track: 10)
                var both = AnalysisFrame(time: a.time, faces: a.faces + b.faces, poses: a.poses + b.poses)
                if tick == 60 {
                    if variant == 0 {
                        let poor = FaceSample(id: 9, box: a.faces[0].box, points: [], quality: 0.15,
                                              brow: nil, eye: nil, mouth: nil)
                        both = AnalysisFrame(time: a.time, faces: [poor] + b.faces, poses: both.poses)
                    } else if variant == 1 {
                        both.poses += a.poses
                    } else {
                        both.poses = b.poses
                    }
                }
                history.append(both)
                frames.append(both)
            }
            XCTAssertEqual(history.assessment(for: 9, at: 25).status, .insufficient)
            XCTAssertEqual(history.assessment(for: 10, at: 25).status, .measured)
            XCTAssertNil(ShoulderHistory.rate(in: frames, for: 9, at: 25))
            XCTAssertNotNil(ShoulderHistory.rate(in: frames, for: 10, at: 25))
        }
    }

    func testCoherentCameraPanZoomAndOpposedShouldersSuppressRhythm() throws {
        for variant in 0...3 {
            var history = ShoulderHistory()
            for tick in 0...125 {
                let sample = frame(tick)
                let y = try XCTUnwrap(sample.poses[0].joints[.leftShoulder]).y
                let delta = y - 0.65
                let head = variant == 0 ? delta : 0
                let pan = variant == 1 ? delta : 0
                let zoom = variant == 2 ? delta : 0
                let face = FaceSample(id: 9, box: sample.faces[0].box.offsetBy(dx: pan, dy: head),
                                      points: [], quality: 1, brow: nil, eye: nil, mouth: nil)
                let joints: [PostureSample.Joint: CGPoint] = [
                    .leftShoulder: CGPoint(x: 0.65 + pan + zoom / 2, y: y),
                    .rightShoulder: CGPoint(x: 0.35 + pan - zoom / 2, y: variant == 3 ? 0.65 - delta * 0.5 : y)
                ]
                let pose = try XCTUnwrap(PostureSample(time: sample.time, track: 9, joints: joints,
                                                        size: CGSize(width: 1280, height: 720)))
                history.append(AnalysisFrame(time: sample.time, faces: [face], poses: [pose]))
            }
            let result = history.assessment(for: 9, at: 25)
            XCTAssertEqual(result.status, .unstable)
            XCTAssertNil(result.cyclesPerMinute)
            if variant == 3 { XCTAssertLessThan(try XCTUnwrap(result.bilateralAgreement), -0.95) }
            else { XCTAssertGreaterThan(try XCTUnwrap(result.commonMotion), 0.95) }
        }
    }
}
