import Foundation

/// Uses only poses with an unambiguous track. Repeated preview frames may
/// carry the same pose for 200 ms and must not count as independent readings.
final class BodyDynamics {
    private var tracks: [Int: BodyTrack] = [:]

    private var epoch: UInt64?
    private var lastFrame = -Double.infinity

    func reset() {
        tracks.removeAll(keepingCapacity: true)
        epoch = nil
        lastFrame = -.infinity
    }

    func process(_ frame: AnalysisFrame) -> [MotionEvent] {
        guard frame.time.isFinite, frame.time >= 0 else { return [] }
        if epoch != frame.sourceEpoch || frame.time < lastFrame { reset() }
        epoch = frame.sourceEpoch
        lastFrame = frame.time
        var visible = Set<Int>()
        var events: [MotionEvent] = []
        for pose in frame.poses {
            guard pose.isStable, let face = pose.matchedFace(in: frame) else { continue }
            let id = face.id
            visible.insert(id)
            var state = tracks[id] ?? BodyTrack()
            guard pose.time > state.last else { continue }
            if pose.time - state.last > 0.35 { state = BodyTrack() }
            state.observe(pose, face: face, faces: frame.faces, events: &events)
            tracks[id] = state
        }
        for i in events.indices {
            events[i].sourceEpoch = frame.sourceEpoch ?? 0
            events[i].confirmation = frame.time
        }
        tracks = tracks.filter { visible.contains($0.key) }
        return events
    }
}

private struct BodyTrack {
    var last = -Double.infinity
    private var scale = ScaleChange()
    private var left = WristMotion()
    private var right = WristMotion()
    private var tilt = ScaleChange()

    mutating func observe(_ pose: PostureSample, face: FaceSample, faces: [FaceSample], events: inout [MotionEvent]) {
        let t = pose.time
        last = t
        guard let a = pose.joints[.leftShoulder], let b = pose.joints[.rightShoulder],
              let angle = pose.shoulderTilt, abs(angle) < 35, face.box.midY < min(a.y, b.y) else {
            self = BodyTrack()
            last = t
            return
        }
        let span = abs(a.x - b.x)
        guard span > 0 else { return }
        // Face width relative to the shoulders rejects uniform zoom. This is a
        // perspective cue for leaning, not a 3D distance or spine angle.
        let ratio = face.box.width / span
        if let marker = scale.observe(t, value: ratio, threshold: 16, reference: nil, id: face.id, category: .lean,
                                      up: "Lean cue · face larger vs shoulders",
                                      down: "Lean cue · face smaller vs shoulders") {
            events.append(marker)
        }
        // A change in the vertical drop across shoulder span is unitless.
        if let marker = tilt.observe(t, value: tan(angle * .pi / 180), threshold: 14, reference: 1, id: face.id, category: .shoulderSlope,
                                     up: "Shoulder slope increased · % span", down: "Shoulder slope decreased · % span") {
            events.append(marker)
        }
        let center = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        // A skeleton can reach into a neighbouring tile during occlusion.
        // Reject a wrist inside another face instead of mixing approach bouts.
        func observed(_ joint: PostureSample.Joint) -> CGPoint? {
            guard let point = pose.joints[joint],
                  !faces.contains(where: { $0.id != face.id && $0.box.contains(point) }) else { return nil }
            return point
        }
        left.observe(observed(.leftWrist), t, face, center, span, "Left", &events)
        right.observe(observed(.rightWrist), t, face, center, span, "Right", &events)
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

    mutating func observe(_ wrist: CGPoint?, _ t: Double, _ face: FaceSample, _ center: CGPoint,
                          _ span: Double, _ side: String, _ events: inout [MotionEvent]) {
        guard let wrist else { self = WristMotion(); return }
        let dx = (wrist.x - face.box.midX) / face.box.width
        let dy = (wrist.y - face.box.midY) / face.box.height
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
                events.append(MotionEvent(track: face.id, start: start, end: t,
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
        let y = vertical.observe((wrist.y - center.y) / face.box.height, time: t)
        if let swing = x ?? y, t - lastRepetition > 1.0 {
            let reference = x == nil ? "face height" : "shoulder span"
            events.append(MotionEvent(track: face.id, start: swing.start, end: t,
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
