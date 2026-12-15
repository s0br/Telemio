import Foundation

/// Uses only poses with an unambiguous track. Repeated preview frames may
/// carry the same pose for 200 ms and must not count as independent readings.
final class BodyDynamics {
    // Grouping mutable fields in one struct reduces Swift class exclusivity checks to 1 per frame.
    private struct State {
        // Parallel contiguous arrays avoid per-frame Set/Dictionary heap allocations and hashing.
        var trackIDs: [Int] = []
        var trackStates: [BodyTrack] = []
        var tick: UInt64 = 0
        var epoch: UInt64?
        var lastFrame = -Double.infinity

        mutating func reset() {
            trackIDs.removeAll(keepingCapacity: true)
            trackStates.removeAll(keepingCapacity: true)
            tick = 0
            epoch = nil
            lastFrame = -.infinity
        }

        mutating func process(_ frame: AnalysisFrame) -> [MotionEvent] {
            guard frame.time.isFinite, frame.time >= 0 else { return [] }
            if epoch != frame.sourceEpoch || frame.time < lastFrame { reset() }
            epoch = frame.sourceEpoch
            lastFrame = frame.time
            tick &+= 1
            let currentTick = tick
            var seenCount = 0
            var events: [MotionEvent] = []
            let poses = frame.poses
            let faces = frame.faces
            for pi in poses.indices {
                guard poses[pi].isStable, let fi = poses[pi].matchedFaceIndex(in: frame) else { continue }
                let id = faces[fi].id
                let faceBox = faces[fi].box
                let poseTime = poses[pi].time
                var slot = -1
                let nTracks = trackIDs.count
                for k in 0..<nTracks where trackIDs[k] == id {
                    slot = k
                    break
                }
                if slot >= 0 {
                    if trackStates[slot].seenTick != currentTick {
                        trackStates[slot].seenTick = currentTick
                        seenCount &+= 1
                    }
                    guard poseTime > trackStates[slot].last else { continue }
                    if poseTime - trackStates[slot].last > 0.35 {
                        trackStates[slot] = BodyTrack(seenTick: currentTick)
                    }
                    trackStates[slot].observe(poses[pi], faceID: id, faceBox: faceBox, faces: faces, events: &events)
                } else {
                    guard poseTime > -Double.infinity else { continue }
                    var state = BodyTrack(seenTick: currentTick)
                    state.observe(poses[pi], faceID: id, faceBox: faceBox, faces: faces, events: &events)
                    trackIDs.append(id)
                    trackStates.append(state)
                    seenCount &+= 1
                }
            }
            if !events.isEmpty {
                let evEpoch = frame.sourceEpoch ?? 0
                let evTime = frame.time
                for i in events.indices {
                    events[i].sourceEpoch = evEpoch
                    events[i].confirmation = evTime
                }
            }
            if seenCount != trackIDs.count {
                var write = 0
                for read in 0..<trackIDs.count {
                    if trackStates[read].seenTick == currentTick {
                        if write != read {
                            trackIDs[write] = trackIDs[read]
                            trackStates[write] = trackStates[read]
                        }
                        write &+= 1
                    }
                }
                if write < trackIDs.count {
                    trackIDs.removeLast(trackIDs.count &- write)
                    trackStates.removeLast(trackStates.count &- write)
                }
            }
            return events
        }
    }

    private var state = State()

    func reset() {
        state.reset()
    }

    func process(_ frame: AnalysisFrame) -> [MotionEvent] {
        state.process(frame)
    }
}

private struct BodyTrack {
    var seenTick: UInt64 = 0
    var last = -Double.infinity
    private var scale = ScaleChange()
    private var left = WristMotion()
    private var right = WristMotion()
    private var tilt = ScaleChange()

    init(seenTick: UInt64 = 0) {
        self.seenTick = seenTick
    }

    @inline(__always)
    private static func isWristOccluded(_ point: CGPoint, faceID: Int, faces: [FaceSample]) -> Bool {
        let px = point.x
        let py = point.y
        for fi in faces.indices {
            if faces[fi].id != faceID {
                let b = faces[fi].box
                if b.size.width > 0 && b.size.height > 0 {
                    if px >= b.origin.x && px < b.origin.x + b.size.width &&
                       py >= b.origin.y && py < b.origin.y + b.size.height {
                        return true
                    }
                } else if b.contains(point) {
                    return true
                }
            }
        }
        return false
    }

    mutating func observe(_ pose: borrowing PostureSample, faceID: Int, faceBox: CGRect,
                          faces: [FaceSample], events: inout [MotionEvent]) {
        let t = pose.time
        last = t
        var leftShoulder: CGPoint? = nil
        var rightShoulder: CGPoint? = nil
        var leftWrist: CGPoint? = nil
        var rightWrist: CGPoint? = nil
        for (joint, pt) in pose.joints {
            switch joint {
            case .leftShoulder: leftShoulder = pt
            case .rightShoulder: rightShoulder = pt
            case .leftWrist: leftWrist = pt
            case .rightWrist: rightWrist = pt
            case .leftElbow, .rightElbow: break
            }
        }
        let faceMidY = faceBox.origin.y + faceBox.size.height * 0.5
        guard let a = leftShoulder, let b = rightShoulder,
              let angle = pose.shoulderTilt, abs(angle) < 35, faceMidY < min(a.y, b.y) else {
            let savedTick = seenTick
            self = BodyTrack(seenTick: savedTick)
            last = t
            return
        }
        let span = abs(a.x - b.x)
        guard span > 0 else { return }
        // Face width relative to the shoulders rejects uniform zoom. This is a
        // perspective cue for leaning, not a 3D distance or spine angle.
        let ratio = faceBox.size.width / span
        if let marker = scale.observe(t, value: ratio, threshold: 16, reference: nil, id: faceID, category: .lean,
                                      up: "Lean cue · face larger vs shoulders",
                                      down: "Lean cue · face smaller vs shoulders") {
            events.append(marker)
        }
        // A change in the vertical drop across shoulder span is unitless.
        if let marker = tilt.observe(t, value: tan(angle * .pi / 180), threshold: 14, reference: 1, id: faceID, category: .shoulderSlope,
                                     up: "Shoulder slope increased · % span", down: "Shoulder slope decreased · % span") {
            events.append(marker)
        }
        let center = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        // A skeleton can reach into a neighbouring tile during occlusion.
        // Reject a wrist inside another face instead of mixing approach bouts.
        let obsLeft: CGPoint? = if let lw = leftWrist, !Self.isWristOccluded(lw, faceID: faceID, faces: faces) { lw } else { nil }
        let obsRight: CGPoint? = if let rw = rightWrist, !Self.isWristOccluded(rw, faceID: faceID, faces: faces) { rw } else { nil }
        left.observe(obsLeft, t, faceID, faceBox, center, span, "Left", &events)
        right.observe(obsRight, t, faceID, faceBox, center, span, "Right", &events)
    }
}

/// A causal baseline, with hysteresis so that a held pose creates one marker.
private struct ScaleChange {
    private var referenceValue: Double?
    private var count = 0
    private var began = 0.0
    private var peak = 0.0
    private var peakTime = 0.0
    private var emitted = false

    mutating func observe(_ time: Double, value: Double, threshold: Double, reference: Double?,
                          id: Int, category: MotionEvent.Category, up: String, down: String) -> MotionEvent? {
        guard value.isFinite else { return nil }
        let base = referenceValue ?? value
        if count < 6 {
            count += 1
            referenceValue = base + (value - base) / Double(count)
            return nil
        }
        guard (reference ?? base) > 0 else { return nil }
        let delta = 100 * (value - base) / (reference ?? base)
        if abs(delta) < threshold * 0.5 || delta * peak < 0 {
            peak = 0
            emitted = false
        }
        guard abs(delta) >= threshold else {
            referenceValue = base + (value - base) * 0.025
            return nil
        }
        if peak == 0 { began = time }
        if abs(delta) > abs(peak) { peak = delta; peakTime = time }
        guard !emitted, time - began >= 0.35 else { return nil }
        emitted = true
        return MotionEvent(track: id, start: began, end: time, label: peak > 0 ? up : down,
                           change: peak, peakTime: peakTime, category: category)
    }
}

private struct WristMotion {
    private var handStart: Double?
    private var lastNear = -Double.infinity
    private var emitted = false
    private var initialDistance: Double?
    private var lastFar = -Double.infinity
    private var closest = Double.infinity
    private var closestTime = 0.0
    private var horizontal = Alternations()
    private var vertical = Alternations()
    private var lastRepetition = -Double.infinity

    mutating func observe(_ wrist: CGPoint?, _ t: Double, _ faceID: Int, _ faceBox: CGRect, _ center: CGPoint,
                          _ span: Double, _ side: String, _ events: inout [MotionEvent]) {
        guard let wrist else { self = WristMotion(); return }
        let faceMidX = faceBox.origin.x + faceBox.size.width * 0.5
        let faceMidY = faceBox.origin.y + faceBox.size.height * 0.5
        let dx = (wrist.x - faceMidX) / faceBox.size.width
        let dy = (wrist.y - faceMidY) / faceBox.size.height
        let distance = hypot(dx, dy)
        if distance > 1.0 {
            handStart = nil
            lastNear = -Double.infinity
            emitted = false
            initialDistance = distance
            lastFar = t
            closest = .infinity
        } else if distance < 0.78 {
            if handStart == nil {
                if t - lastFar > 0.75 { initialDistance = nil }
                handStart = t
            }
            lastNear = t
            if distance < closest { closest = distance; closestTime = t }
            // Need a previously observed approach. A stationary wrist near a
            // face at first acquisition cannot establish a movement.
            if let start = handStart, let initialDistance, !emitted, t - start >= 0.19 {
                emitted = true
                events.append(MotionEvent(track: faceID, start: start, end: t,
                    label: side + " wrist near face", change: 100 * (closest / initialDistance - 1),
                    peakTime: closestTime, category: .handNearFace))
            }
        } else if !emitted, handStart != nil, distance > 0.88 || t - lastNear > 0.25 {
            // Cancel an unconfirmed approach if the wrist drifts back into the
            // hysteresis band so two brief unrelated gestures cannot bridge.
            handStart = nil
            lastNear = -Double.infinity
            closest = .infinity
        }
        // Subtract shoulder translation. Normalization along y uses face height
        // because the normalized image axes need not have the same pixel scale.
        let x = horizontal.observe((wrist.x - center.x) / span, time: t)
        let y = vertical.observe((wrist.y - center.y) / faceBox.size.height, time: t)
        if let swing = x ?? y, t - lastRepetition > 1.0 {
            let reference = x == nil ? "face height" : "shoulder span"
            events.append(MotionEvent(track: faceID, start: swing.start, end: t,
                label: side + " wrist repeated movement · % " + reference, change: 100 * swing.distance, peakTime: t, category: .wristMovement))
            lastRepetition = t
        }
    }
}

private struct Alternations {
    private var extreme: Double?
    private var direction = 0.0
    private var start = 0.0
    private var changes = 0
    private var amplitude = 0.0
    private var lastChange = -Double.infinity

    mutating func observe(_ value: Double, time: Double) -> (start: Double, distance: Double)? {
        // A continuous bout creates one marker, even if the wrist keeps
        // moving. A pause starts a fresh sequence.
        if time - lastChange > 0.9 || (changes < 5 && time - start > 3.5) { self = Alternations() }
        guard let previous = extreme else { extreme = value; start = time; lastChange = time; return nil }
        let difference = value - previous
        if direction * difference > 0 { extreme = value; return nil }
        guard abs(difference) >= 0.14 else { return nil }
        extreme = value
        lastChange = time
        direction = difference
        changes += 1
        amplitude = max(amplitude, abs(difference))
        return changes == 5 ? (start, amplitude) : nil
    }
}
