import CMotion
import Foundation

/// Owned by one analysis loop. Start a fresh engine on a seek or change of source.
final class MotionEngine {
    private let state: OpaquePointer
    private var lastFrame = AnalysisFrame(time: 0, faces: [])

    init() {
        state = ltm_create()!
    }

    deinit {
        ltm_destroy(state)
    }

    func resetTracks() {
        ltm_reset_tracks(state)
        lastFrame = AnalysisFrame(time: lastFrame.time, faces: [])
    }

    func process(_ detections: [Detection], at time: Double) -> (frame: AnalysisFrame, events: [MotionEvent]) {
        let batch = detections.prefix(Int(LTM_MAX_FACES))
        let input = batch.map {
            LTMDetection(x: $0.box.origin.x, y: $0.box.origin.y,
                         width: $0.box.size.width, height: $0.box.size.height,
                         quality: $0.quality, brow: $0.brow, eye: $0.eye, mouth: $0.mouth)
        }
        var output = Array(repeating: LTMSample(), count: input.count)
        guard ltm_process(state, time, input, input.count, &output) else { return (lastFrame, []) }

        var faces: [FaceSample] = []
        faces.reserveCapacity(input.count)
        var events: [MotionEvent] = []
        for (detection, sample) in zip(batch, output) where sample.id != 0 {
            let id = Int(sample.id)
            func read(_ value: LTMReading, up: String, down: String) -> Double? {
                guard value.percent.isFinite else { return nil }
                if value.onset.isFinite, value.peak.isFinite {
                    events.append(MotionEvent(track: id, start: value.onset, end: time,
                                              label: value.peak > 0 ? up : down, change: value.peak))
                }
                return value.percent
            }
            faces.append(FaceSample(
                id: id, box: detection.box, points: detection.points.filter { $0.x.isFinite && $0.y.isFinite },
                quality: detection.quality.isFinite ? min(1, max(0, detection.quality)) : 0,
                brow: read(sample.brow, up: "Brow raised", down: "Brow lowered"),
                eye: read(sample.eye, up: "Eyes widened", down: "Eyes narrowed"),
                mouth: read(sample.mouth, up: "Mouth opened", down: "Mouth narrowed")
            ))
            var opening = LTMReading()
            if ltm_sustained_opening(state, sample.id, &opening) {
                events.append(MotionEvent(track: id, start: opening.onset, end: time,
                                          label: "Sustained opening", change: opening.peak))
            }
        }
        lastFrame = AnalysisFrame(time: time, faces: faces)
        return (lastFrame, events)
    }
}
