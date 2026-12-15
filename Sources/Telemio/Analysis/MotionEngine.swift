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
    private var inputScratch: [TelemioDetection] = []
    private var outputScratch: [TelemioSample] = []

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
        let count = min(detections.count, Int(TELEMIO_MAX_FACES))
        inputScratch.removeAll(keepingCapacity: true)
        if inputScratch.capacity < count { inputScratch.reserveCapacity(count) }
        for i in 0..<count {
            let d = detections[i]
            inputScratch.append(TelemioDetection(x: d.box.origin.x, y: d.box.origin.y,
                                                 width: d.box.size.width, height: d.box.size.height,
                                                 quality: d.quality, brow: d.brow, eye: d.eye, mouth: d.mouth))
        }
        if outputScratch.count < count {
            outputScratch = Array(repeating: TelemioSample(), count: count)
        }
        let ok = inputScratch.withUnsafeBufferPointer { inBuf in
            outputScratch.withUnsafeMutableBufferPointer { outBuf in
                telemio_process(state, time, inBuf.baseAddress, count, outBuf.baseAddress)
            }
        }
        guard ok else { return (lastFrame, []) }

        lastTime = time
        var faces: [FaceSample] = []
        faces.reserveCapacity(count)
        var events: [MotionEvent] = []
        var updatedLow: UInt64 = 0
        var updatedHigh: Set<Int>?
        var updatedCount = 0
        for i in 0..<count {
            let sample = outputScratch[i]
            guard sample.id != 0 else { continue }
            let detection = detections[i]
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
                id: id, box: detection.box, points: detection.points,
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
                if id >= 1 && id <= 64 {
                    let bit = UInt64(1) << (id - 1)
                    if updatedLow & bit == 0 { updatedLow |= bit; updatedCount += 1 }
                } else {
                    if updatedHigh == nil { updatedHigh = [] }
                    if updatedHigh!.insert(id).inserted { updatedCount += 1 }
                }
            }
            faces.append(face)
            var opening = TelemioReading()
            if telemio_sustained_opening(state, sample.id, &opening) {
                _ = read(opening, TELEMIO_OPENING, .sustainedOpening, up: "Sustained opening", down: "Sustained opening")
            }
        }
        if updatedCount < facialTracks.count {
            var staleIDs: [Int] = []
            for (id, track) in facialTracks {
                let wasUpdated = (id >= 1 && id <= 64)
                    ? ((updatedLow & (UInt64(1) << (id - 1))) != 0)
                    : (updatedHigh?.contains(id) ?? false)
                if !wasUpdated {
                    if time - track.last <= 0.4 + 1e-9 {
                        track.interrupt()
                    } else {
                        staleIDs.append(id)
                    }
                }
            }
            for id in staleIDs { facialTracks[id] = nil }
        }
        for i in events.indices { events[i].sourceEpoch = sourceEpoch }
        lastFrame = AnalysisFrame(time: time, faces: faces, sourceEpoch: sourceEpoch)
        return (lastFrame, events)
    }
}
