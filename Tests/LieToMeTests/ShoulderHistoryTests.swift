import XCTest
@testable import LieToMe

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
