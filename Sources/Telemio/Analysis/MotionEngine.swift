import CMotion
import Foundation

/// Owned by one analysis loop. Start a fresh engine on a seek or change of source.
final class MotionEngine {
    private let state: OpaquePointer
    private var sourceEpoch = UInt64.random(in: 1..<(1 << 52))
    private var lastFrame = AnalysisFrame(time: 0, faces: [])
    private var lastTime = -Double.infinity
    private(set) var eyeLines: [Int: TiltWindow.EyeLine] = [:]
    private var facialTracks: [Int: FacialTrack] = [:]

    init() {
        state = telemio_create()!
    }

    deinit {
        telemio_destroy(state)
    }

    func resetTracks() {
        telemio_reset_tracks(state)
        sourceEpoch &+= 1
        facialTracks.removeAll(keepingCapacity: true)
        lastFrame = AnalysisFrame(time: lastFrame.time, faces: [])
    }

    func process(_ detections: [Detection], at time: Double,
                 change: SceneCuts.Change = .init()) -> (frame: AnalysisFrame, events: [MotionEvent]) {
        eyeLines.removeAll(keepingCapacity: true)
        // Never mutate continuity on a rejected timestamp, including a stale cut.
        guard time.isFinite, time >= 0, time > lastTime else { return (lastFrame, []) }
        if change.global != nil {
            resetTracks()
        } else {
            for id in change.retired.keys where id > 0 {
                telemio_retire_track(state, UInt64(id))
                facialTracks[id] = nil
            }
        }
        let batch = detections.prefix(Int(TELEMIO_MAX_FACES))
        let input = batch.map {
            TelemioDetection(x: $0.box.origin.x, y: $0.box.origin.y,
                         width: $0.box.size.width, height: $0.box.size.height,
                         quality: $0.quality, brow: $0.brow, eye: $0.eye, mouth: $0.mouth)
        }
        var output = Array(repeating: TelemioSample(), count: input.count)
        guard telemio_process(state, time, input, input.count, &output) else { return (lastFrame, []) }

        lastTime = time
        var faces: [FaceSample] = []
        faces.reserveCapacity(input.count)
        var events: [MotionEvent] = []
        var updated = Set<Int>()
        for (detection, sample) in zip(batch, output) where sample.id != 0 {
            let id = Int(sample.id)
            if let line = detection.coarseTilt { eyeLines[id] = line }
            func read(_ value: TelemioReading, _ channel: Int, _ kind: MotionEvent.Category,
                      up: String, down: String) -> Double? {
                guard value.percent.isFinite else { return nil }
                var timing = TelemioEventTiming()
                if value.onset.isFinite, telemio_event_timing(state, sample.id, UInt32(channel), &timing),
                   timing.confirmation == time, timing.peak.isFinite,
                   timing.peakTime >= timing.onset, timing.peakTime <= time {
                    events.append(MotionEvent(track: id, start: timing.onset, end: time,
                        label: timing.peak > 0 ? up : down, change: timing.peak, peakTime: timing.peakTime,
                        category: kind, confirmation: timing.confirmation))
                }
                return value.percent
            }
            var face = FaceSample(
                id: id, box: detection.box, points: detection.points.filter { $0.x.isFinite && $0.y.isFinite },
                quality: detection.quality.isFinite ? min(1, max(0, detection.quality)) : 0,
                brow: read(sample.brow, TELEMIO_BROW, .brow, up: "Brow raised", down: "Brow lowered"),
                eye: read(sample.eye, TELEMIO_EYE, .eye, up: "Eyes widened", down: "Eyes narrowed"),
                mouth: read(sample.mouth, TELEMIO_MOUTH, .mouth, up: "Mouth opened", down: "Mouth narrowed")
            )
            if let geometry = detection.geometry, (0.5...1).contains(face.quality) {
                // Keep calibrated facial baselines across brief dropouts (<= 0.4 s)
                // while canceling any pending unconfirmed movement so a dropout,
                // quality dip, or scene cut can never complete a blink/nod/shake.
                let track: FacialTrack
                if let old = facialTracks[id], time - old.last <= 0.4 + 1e-9 {
                    if old.last != lastFrame.time || time - old.last > 0.25 { old.interrupt() }
                    track = old
                } else {
                    track = FacialTrack()
                    facialTracks[id] = track
                }
                face.dynamics = track.measure(geometry, at: time, id: id, mouth: detection.mouth,
                                              mouthDelta: face.quality >= 0.6 ? face.mouth : nil, events: &events)
                updated.insert(id)
            }
            faces.append(face)
            var opening = TelemioReading()
            if telemio_sustained_opening(state, sample.id, &opening) {
                _ = read(opening, TELEMIO_OPENING, .sustainedOpening, up: "Sustained opening", down: "Sustained opening")
            }
        }
        if !facialTracks.isEmpty {
            var kept: [Int: FacialTrack] = [:]
            kept.reserveCapacity(facialTracks.count)
            for (id, track) in facialTracks {
                if updated.contains(id) {
                    kept[id] = track
                } else if time - track.last <= 0.4 + 1e-9 {
                    track.interrupt()
                    kept[id] = track
                }
            }
            facialTracks = kept
        }
        for i in events.indices { events[i].sourceEpoch = sourceEpoch }
        lastFrame = AnalysisFrame(time: time, faces: faces, sourceEpoch: sourceEpoch)
        return (lastFrame, events)
    }
}
