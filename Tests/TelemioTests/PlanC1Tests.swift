import Foundation
import XCTest
@testable import Telemio

final class PlanC1Tests: XCTestCase {
    private let line = TranscriptLine(start: 0, end: 4, speaker: "", text: "Please show me the setup.")
    private let scope = SpeakerLinker.Scope(generation: UUID(), scan: UUID(), voice: UUID(),
                                            transcript: UUID(), track: 0)
    private let bits = [1,0,1,1,0,0,0,1,0,1, 0,1,0,0,1,1,0,0,0,1,
                        0,0,1,0,0,1,1,1,0,0, 1,0,1,1,1,1,0,0,1,0]

    private func audio(source: VoicePoint.Source = .file(track: 0), silent: Bool = false,
                       missing: Int? = nil) -> VoiceTrace {
        var trace = VoiceTrace()
        for i in bits.indices where missing != i {
            let active = bits[i] == 1 && !silent
            let point = VoicePoint(time: Double(i + 1) / 10, pitchHz: active ? 152 : nil,
                                   levelDB: active ? -18 : -58, source: source)
            trace.append([point])
        }
        return trace
    }

    private enum Scene {
        case speaker, offCamera, tie, frozen, weak, cut, epochChange, recycled, noLandmarks
    }

    private func video(_ scene: Scene = .speaker, lag: Int = 0, epoch: UInt64 = 42) -> RecordedFrameStore {
        let store = RecordedFrameStore()
        for i in bits.indices {
            let time = Double(i) / 10
            let open = bits.indices.contains(i - lag) && bits[i - lag] == 1 && scene != .frozen
            func face(_ id: Int, _ talking: Bool) -> FaceSample {
                let x = id == 8 || (scene == .recycled && i >= 20) ? 0.65 : 0.11
                return FaceSample(id: id, box: CGRect(x: x, y: 0.2, width: 0.22, height: 0.3),
                                  points: scene == .noLandmarks ? [] : [.zero],
                                  quality: scene == .weak && i >= 25 ? 0.22 : 0.9,
                                  brow: nil, eye: nil, mouth: nil,
                                  dynamics: FaceDynamics(lipGap: talking && open ? 9.5 : 0.2))
            }
            let faces = scene == .offCamera ? [face(8, false)] : [face(7, true), face(8, scene == .tie)]
            let token = scene == .epochChange && i >= 20 ? epoch + 1 : epoch
            store.append([AnalysisFrame(time: time, faces: faces, sourceEpoch: token)],
                         cuts: scene == .cut && i == 20 ? [time] : [])
        }
        return store
    }

    private func inspect(_ frames: RecordedFrameStore, trace: VoiceTrace? = nil, prior: TurnLink? = nil,
                         extra: [TranscriptLine] = [], enabled: Bool = true) -> SpeakerLinker.Inspection {
        SpeakerLinker.inspect(scope: scope, line: line, lines: [line] + extra, prior: prior,
                              frames: frames, trace: trace ?? audio(), experimental: enabled)
    }

    func testLagDirectionCoverageAndSilentListener() throws {
        for lag in [-2, 0, 2] {
            let item = inspect(video(lag: lag))
            let match = try XCTUnwrap(item.assessment?.suggestion)
            XCTAssertEqual(item.suggested?.track, 7)
            XCTAssertEqual(match.lagMS, lag * 100)
            XCTAssertEqual(match.pairedBins, 40 - abs(lag))
            XCTAssertEqual(item.assessment?.audioBins, 40)
            XCTAssertEqual(item.assessment?.mouthBins, 40)
            XCTAssertEqual(item.samples.map(\.track), [7, 8])
            XCTAssertEqual(item.assessment?.ranked.map(\.track), [7])
            XCTAssertNil(item.prior)
            XCTAssertEqual(line.speaker, "")
        }
        let tie = inspect(video(.tie))
        XCTAssertEqual(tie.assessment?.ranked.map(\.track), [7, 8])
        XCTAssertEqual(tie.assessment?.refusal, .ambiguous)
        XCTAssertNil(tie.suggested)
    }

    func testAbstainsOnUnknownOrUnsafeSignals() throws {
        for scene in [Scene.offCamera, .tie, .frozen, .weak, .cut, .epochChange, .recycled, .noLandmarks] {
            let item = inspect(video(scene))
            XCTAssertNil(item.suggested, "\(scene)")
            XCTAssertNotNil(item.warning, "\(scene)")
        }
        XCTAssertEqual(inspect(video(.weak)).assessment?.mouthBins, 25)
        XCTAssertNil(inspect(video(lag: 6)).suggested, "Dubbed beyond the lag window")
        let frames = video()
        XCTAssertNil(inspect(frames, trace: audio(silent: true)).suggested)
        XCTAssertNil(inspect(frames, trace: audio(missing: 19)).suggested)
        for source in [VoicePoint.Source.microphone, .application, .file(track: 1), .unspecified] {
            XCTAssertNil(inspect(frames, trace: audio(source: source)).suggested)
        }
        let overlap = TranscriptLine(start: 3.9, end: 4.25, speaker: "", text: "Yes.")
        XCTAssertNil(inspect(frames, extra: [overlap]).suggested)
        let adjacent = TranscriptLine(start: 4, end: 4.25, speaker: "", text: "Yes.")
        XCTAssertNotNil(inspect(frames, extra: [adjacent]).suggested)
        XCTAssertTrue(inspect(frames, extra: [line]).samples.isEmpty)
    }

    func testNoModelNeededForManualLinkAndStaleWitnessFailsClosed() throws {
        let frames = video(.noLandmarks)
        let item = inspect(frames, trace: VoiceTrace(), enabled: false)
        XCTAssertNil(item.assessment)
        let sample = try XCTUnwrap(item.samples.first)
        let change = try XCTUnwrap(item.change(to: sample))
        func apply(_ store: RecordedFrameStore, lines: [TranscriptLine], current: SpeakerLinker.Scope) -> ReactionReview? {
            change.applying(to: ReactionReview(), scope: current, lines: lines, frames: store)
        }
        let updated = try XCTUnwrap(apply(frames, lines: [line], current: scope))
        XCTAssertEqual(updated.links.map(\.track), [7])
        XCTAssertTrue(updated.edits.isEmpty)
        XCTAssertFalse(sample.matches(frames.exact(at: sample.time - 0.1)?.frame))
        XCTAssertNil(apply(video(.noLandmarks, epoch: 84), lines: [line], current: scope))
        XCTAssertNil(apply(video(.recycled), lines: [line], current: scope))
        let edited = TranscriptLine(start: 0, end: 4, speaker: "Kim", text: line.text)
        XCTAssertNil(apply(frames, lines: [edited], current: scope))
        XCTAssertNil(apply(frames, lines: [line, line], current: scope))
        let changed = SpeakerLinker.Scope(generation: scope.generation, scan: scope.scan, voice: scope.voice,
                                          transcript: scope.transcript, track: 1)
        XCTAssertNil(apply(frames, lines: [line], current: changed))
        let rescanned = SpeakerLinker.Scope(generation: scope.generation, scan: UUID(), voice: scope.voice,
                                           transcript: scope.transcript, track: 0)
        XCTAssertNil(apply(frames, lines: [line], current: rescanned))
        frames.close()
        XCTAssertNil(apply(frames, lines: [line], current: scope))
    }

    func testExplicitRejectAcceptEditRemoveAndUndo() throws {
        let frames = video()
        var context = ReviewContext()
        var review = SpeakerLinker.Review()
        review.resetIfNeeded(scope)
        let item = inspect(frames)
        let first = try XCTUnwrap(item.suggested)
        review.reject(item)
        XCTAssertTrue(review.isRejected(item))
        XCTAssertTrue(context.review.isEmpty)
        func undo() {
            review.undo(scope: scope, links: context.review.links, canRestore: !context.undo.isEmpty) {
                context.undoLast()
            }
        }
        undo()
        XCTAssertFalse(review.isRejected(item))
        func confirm(_ change: SpeakerLinker.Change) throws {
            let updated = try XCTUnwrap(change.applying(to: context.review, scope: scope, lines: [line], frames: frames))
            context.change { $0 = updated }
            review.record(change)
        }
        let accept = try XCTUnwrap(item.change(to: first))
        try confirm(accept)
        XCTAssertEqual(context.review.links.map(\.track), [7])
        XCTAssertNil(accept.applying(to: context.review, scope: scope, lines: [line], frames: frames))
        let edit = inspect(frames, prior: context.review.links.first)
        XCTAssertTrue(edit.priorVerified)
        try confirm(XCTUnwrap(edit.change(to: edit.samples.last)))
        XCTAssertEqual(context.review.links.map(\.track), [8])
        let remove = inspect(frames, prior: context.review.links.first)
        try confirm(XCTUnwrap(remove.change(to: nil)))
        XCTAssertTrue(context.review.isEmpty)
        undo()
        XCTAssertEqual(context.review.links.map(\.track), [8])
        undo()
        XCTAssertEqual(context.review.links.map(\.track), [7])
        undo()
        XCTAssertTrue(context.review.isEmpty)
        XCTAssertFalse(review.canUndo(scope: scope, links: [], canRestore: true))
    }

    func testEvaluationKeepsCoverageAndPrecisionSeparateAndDoesNotSerializeTracks() throws {
        var summary = MouthSynchronization.Summary()
        for (scene, known) in [(Scene.speaker, true), (.speaker, false), (.frozen, true)] {
            let source = video(scene)
            let window = MouthSynchronization.Window(start: 0, end: 4,
                target: known ? .init(x: 0.2, y: 0.3) : nil)
            var sync = try MouthSynchronization(window: window, audio: audio().points[...])
            for i in bits.indices {
                let entry = try XCTUnwrap(source.exact(at: Double(i) / 10))
                sync.observe(entry.frame, cut: entry.cut)
            }
            summary.record(sync)
        }
        XCTAssertEqual(summary.coverage, 2.0 / 3)
        XCTAssertEqual(summary.precision, 0.5)
        let payload = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        for key in ["ranked", "box", "target", "track", "sampleTime"] {
            XCTAssertFalse(payload.contains(key))
        }
    }
}
