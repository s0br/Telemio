import AVFoundation
import SwiftUI
import XCTest
@testable import Telemio

final class FocusAndSceneReviewTests: XCTestCase {
    private let box = CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)

    private func face(_ id: Int = 7, at rect: CGRect? = nil, quality: Double = 1) -> FaceSample {
        FaceSample(id: id, box: rect ?? box, points: [], quality: quality, brow: nil, eye: nil, mouth: nil)
    }

    private func pose(_ id: Int? = 7) throws -> PostureSample {
        try XCTUnwrap(PostureSample(time: 0, track: id, joints: [
            .leftShoulder: CGPoint(x: 0.2, y: 0.55), .rightShoulder: CGPoint(x: 0.55, y: 0.55),
            .leftElbow: CGPoint(x: 0.15, y: 0.7), .leftWrist: CGPoint(x: 0.2, y: 0.8)
        ], size: CGSize(width: 640, height: 480)))
    }

    func testFocusRejectsAmbiguousBoundaryAndRequiresOneUsableMeasurement() throws {
        func sample(_ rect: CGRect, quality: Double = 0.5, points: [CGPoint] = [.zero],
                    eye: Double = 0.2) -> Detection {
            Detection(box: rect, points: points, quality: quality, brow: .nan, eye: eye, mouth: .nan)
        }
        let quarter = CGRect(x: 0.25, y: 0.25, width: 0.125, height: 0.125)
        let half = CGRect(x: 0.25, y: 0.25, width: 0.125, height: 0.25)
        XCTAssertEqual(try FocusedAnalysis.select([sample(half)], target: box, neighbors: [])?.eye, 0.2)
        XCTAssertNil(try FocusedAnalysis.select([sample(quarter)], target: box, neighbors: []))
        XCTAssertThrowsError(try FocusedAnalysis.select([sample(box), sample(quarter)], target: box,
                                                        neighbors: [])) {
            XCTAssertEqual($0 as? FocusedAnalysis.Failure, .uncertain)
        }
        for candidate in [sample(box, points: []), sample(box, quality: .nan), sample(box, eye: .infinity),
                          sample(box.offsetBy(dx: 0.07, dy: 0)), sample(box.offsetBy(dx: 0, dy: -0.07))] {
            XCTAssertNil(try FocusedAnalysis.select([candidate], target: box, neighbors: []))
        }
    }

    func testClippedRightBottomCropAndPixelFloor() throws {
        let target = CGRect(x: 0.75, y: 0.75, width: 0.25, height: 0.25)
        XCTAssertNil(FocusedAnalysis.Region(target: target, width: 63, height: 64, padding: 1))
        let region = try XCTUnwrap(FocusedAnalysis.Region(target: target, width: 64, height: 64, padding: 1))
        XCTAssertEqual(region.pixels, CGRect(x: 32, y: 32, width: 32, height: 32))
        let local = Detection(box: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
                              points: [.zero, CGPoint(x: 1, y: 1)], quality: 1, brow: 0, eye: 1, mouth: 0)
        let mapped = region.mapped(local)
        XCTAssertEqual(mapped.box, target)
        XCTAssertEqual(mapped.points, [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 1)])
    }

    func testInvalidTimesAndMissingSourceNeverProduceAFocusedSample() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        for time in [Double.nan, .infinity, -1, 0] {
            do {
                _ = try await FocusedAnalysis.run(missing, frame: AnalysisFrame(time: time, faces: [face()]),
                                                  track: 7)
                XCTFail("No source frame exists")
            } catch {
                if time != 0 {
                    XCTAssertEqual(error as? FocusedAnalysis.Failure, .invalid)
                } else if !FaceDetector.supportsSurfaces {
                    XCTAssertEqual(error as? FocusedAnalysis.Failure, .unavailable)
                } else {
                    XCTAssertFalse(error is CancellationError)
                }
            }
        }
        let failures: [FocusedAnalysis.Failure] = [.invalid, .unavailable, .uncertain, .missing]
        XCTAssertEqual(Set(failures.compactMap { $0.errorDescription }).count, 4)
        XCTAssertTrue(failures.allSatisfy { !$0.localizedDescription.contains("/") })
    }

    func testCoverageSeparatesHeldStaleAmbiguousAndUnmatchedSkeletons() throws {
        let valid = try pose(), unmatched = try pose(nil)
        var weak = valid
        weak.context = [.weak, .partial]
        var coverage = SceneContext.Coverage()
        for (time, poses) in [(0.2, [valid, unmatched]), (0.202, [valid]), (0.1, [valid, valid]), (0.1, [weak])] {
            coverage.count(AnalysisFrame(time: time, faces: [face()], poses: poses))
        }
        XCTAssertEqual(coverage.opportunities, 4)
        XCTAssertEqual(coverage.visibleShoulders, 1)
        XCTAssertEqual(coverage.usableArms, 1)
        XCTAssertEqual(coverage.exclusions, 3)
        XCTAssertEqual(coverage.unmatched, 1)
        XCTAssertEqual(coverage.cueCounts, ["Weak tracking": 1, "Shoulders obscured": 1])
    }

    func testRingIgnoresNeighborAndExpiresAfterGapsOrBackwardsTime() throws {
        let subject = face(), other = face(8, at: box.offsetBy(dx: 0.26, dy: 0))
        let scene = SceneContext(), skeleton = try pose()
        func cues(_ time: Double, _ value: Int) throws -> [SceneContext.Cue] {
            let sample = scene.assess(at: time, faces: [subject, other], poses: [skeleton]) { x, y in
                XCTAssertFalse(subject.box.contains(CGPoint(x: x, y: y)))
                XCTAssertFalse(other.box.contains(CGPoint(x: x, y: y)))
                return value
            }
            return try XCTUnwrap(sample.first).context ?? []
        }
        XCTAssertEqual(try cues(0, 100), [])
        XCTAssertEqual(try cues(0.65, 124), [.illumination])
        XCTAssertEqual(try cues(1.31, 80), [])
        XCTAssertEqual(try cues(1.2, 160), [])
        XCTAssertTrue(scene.assess(at: .nan, faces: [subject], poses: [skeleton]).isEmpty)
        XCTAssertEqual(try cues(1.3, 80), [])
    }

    func testUnassignedYawnIsNotAttributedToTheSelectedTrack() throws {
        let json = #"{"events":[{"category":"yawn","start":2},{"category":"blink","start":1},{"category":"yawn","start":3,"track":7}]}"#
        XCTAssertThrowsError(try BodyReviewLabels.imported(Data(json.utf8), duration: 5))
        let anonymous = Data(#"{"events":[{"category":"yawn","start":2},{"category":"blink","start":1}]}"#.utf8)
        let linked = Data(#"{"events":[{"category":"yawn","start":3,"track":7}]}"#.utf8)
        let additions = try BodyReviewLabels.imported(anonymous, duration: 5) +
            BodyReviewLabels.imported(linked, duration: 5)
        XCTAssertEqual(additions.map(\.label), ["Reviewed · Yawn", "Reviewed · Yawn · Track 7"])
        var marks = [MomentMark(time: 2, label: BodyReviewLabels.label("Yawn", track: 7))]
        XCTAssertEqual(BodyReviewLabels.append(additions + additions, to: &marks), 2)
        XCTAssertEqual(marks.count, 3)
        let blink = Data(#"{"events":[{"category":"blink","start":1}]}"#.utf8)
        XCTAssertThrowsError(try BodyReviewLabels.imported(blink, duration: 5))
        XCTAssertThrowsError(try BodyReviewLabels.imported(anonymous, duration: .nan))
    }
}

// Expand the disclosure offscreen. Desktop action dispatch is tested separately.
private final class ReviewControls {
    var expand: (() -> Void)?

    struct Disclosure: DisclosureGroupStyle {
        let controls: ReviewControls
        func makeBody(configuration: Configuration) -> some View {
            controls.expand = { configuration.isExpanded = true }
            return VStack {
                configuration.label
                if configuration.isExpanded { configuration.content }
            }
        }
    }
}

extension FocusAndSceneReviewTests {
    @MainActor
    func testOpeningLiveBodyPanelDoesNotMarkAYawn() async throws {
        let session = Session(readHistory: false)
        defer { session.stopLive(); session.shutdown() }
        session.beginLiveReview(title: "Generated review")
        session.postureEnabled = true
        var skeleton = try pose()
        skeleton.context = [.partial]
        session.trace = [AnalysisFrame(time: 0, faces: [face()], poses: [skeleton])]
        session.selected = 7
        let controls = ReviewControls()
        defer { controls.expand = nil }
        let renderer = ImageRenderer(content: BodyReviewPanel(s: session, track: 7)
            .disclosureGroupStyle(ReviewControls.Disclosure(controls: controls))
            .frame(width: 320).transaction { $0.disablesAnimations = true })
        let collapsed = try XCTUnwrap(renderer.cgImage)
        let expand = try XCTUnwrap(controls.expand)
        expand()
        await Task.yield()
        let opened = try XCTUnwrap(renderer.cgImage)
        XCTAssertGreaterThan(opened.height, collapsed.height)
        XCTAssertTrue(session.marks.isEmpty)
        XCTAssertTrue(session.events.isEmpty)
        XCTAssertEqual(session.currentFrame?.poses.first?.context, [.partial])
    }

    @MainActor
    func testRenderingInspectionAndChangingSelectionLeavesTimelineAlone() throws {
        let session = Session(readHistory: false)
        defer { session.shutdown() }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        session.load(.local(missing))
        session.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        session.trace = [AnalysisFrame(time: 0, faces: [face()], sourceEpoch: 4)]
        session.selected = 7
        session.playing = true
        let renderer = ImageRenderer(content: FocusedAnalysisView(session: session).frame(width: 320))
        XCTAssertNotNil(renderer.cgImage)
        session.selected = 8
        XCTAssertNotNil(renderer.cgImage)
        XCTAssertTrue(session.playing)
        XCTAssertEqual(session.selected, 8)
        XCTAssertEqual(session.currentFrame?.faces.map(\.id), [7])
        XCTAssertEqual(session.currentFrame?.sourceEpoch, 4)
        XCTAssertTrue(session.marks.isEmpty)
        XCTAssertTrue(session.events.isEmpty)
    }
}
