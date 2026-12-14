import Foundation

/// Upright pixel geometry, normalized by eye separation except for degree
/// angles and the two pupil offsets, which are fractions of eye width.
struct FaceGeometry: Codable, Sendable {
    var yaw: Double?
    var pitch: Double?
    var roll: Double?
    var leftEye: Double?
    var rightEye: Double?
    var leftBrow: Double?
    var rightBrow: Double?
    var lipWidth: Double?
    var lipHeight: Double?
    var cornerLift: Double?
    var pupilOffset: Double?

    /// Keep independent losses local to their signal. A missing pupil should
    /// not invalidate lower-face measurements or produce a value of zero.
    func validated() -> Self {
        func valid(_ v: Double?, _ range: ClosedRange<Double>) -> Double? {
            guard let v, v.isFinite, range.contains(v) else { return nil }
            return v
        }
        return Self(yaw: valid(yaw, -180...180), pitch: valid(pitch, -180...180),
                    roll: valid(roll, -180...180), leftEye: valid(leftEye, 0...1),
                    rightEye: valid(rightEye, 0...1), leftBrow: valid(leftBrow, 0...1),
                    rightBrow: valid(rightBrow, 0...1), lipWidth: valid(lipWidth, 0...2),
                    lipHeight: valid(lipHeight, 0...1), cornerLift: valid(cornerLift, -0.35...0.35), pupilOffset: valid(pupilOffset, -0.5...0.5))
    }
}

/// A reading belongs to a single temporary video track. Ratios for the eyes and
/// brows are absolute side-to-side differences as a percentage of the larger
/// side. Lip width and gap are percentages of eye separation. Pupil travel is
/// horizontal displacement from the initial offset, in percent of eye width.
struct FaceDynamics: Codable, Sendable {
    var blinkRate: Double?
    var blinkMS: Double?
    var yaw: Double?
    var pitch: Double?
    var roll: Double?
    var eyeAsymmetry: Double?
    var browAsymmetry: Double?
    var lipWidth: Double?
    var lipGap: Double?
    var pupilShift: Double?
    var blinkEligible: Bool?
    var nodEligible: Bool?
    var shakeEligible: Bool?

    var readings: [(label: String, value: String)] {
        var result: [(String, String)] = []
        func add(_ title: String, _ field: Double?, _ format: String) {
            if let number = field, number.isFinite {
                result.append((title, String(format: format, number)))
            }
        }
        add("Blinks", blinkRate, "%.1f/min")
        add("Last blink", blinkMS, "%.0f ms")
        add("Yaw", yaw, "%+.1f°")
        add("Pitch", pitch, "%+.1f°")
        add("Roll", roll, "%+.1f°")
        add("Eye asymmetry", eyeAsymmetry, "%.0f%%")
        add("Brow asymmetry", browAsymmetry, "%.0f%%")
        add("Lip width / eye span", lipWidth, "%.1f%%")
        add("Lip gap / eye span", lipGap, "%.1f%%")
        add("Pupil shift", pupilShift, "%+.0f%%")
        return result
    }

    var summary: String {
        readings.prefix(3).map { $0.label + " " + $0.value }.joined(separator: "  ·  ")
    }
}

/// An observable change that has returned near its starting value. We keep the
/// measured peak's timestamp separate from the return and never extrapolate.
/// `start` records the visible onset (including a bounded pre-threshold ramp),
/// while `thresholdStart` anchors `support` strictly to sustained post-threshold
/// duration so a single-frame spike after hysteresis hover cannot pass `minimum`.
private struct Excursion {
    let start: Double
    let thresholdStart: Double
    var peak: Double
    var peakTime: Double
    var support: Double

    mutating func add(_ value: Double, time: Double) {
        if abs(value) > abs(peak) { peak = value; peakTime = time }
        support = time - thresholdStart
    }

    func event(_ category: MotionEvent.Category, _ label: String, _ track: Int, _ end: Double) -> MotionEvent {
        MotionEvent(track: track, start: start, end: end, label: label, change: peak,
                    peakTime: peakTime, category: category, recovery: end)
    }
}

private struct Cycle {
    private var active: Excursion?
    private var blocked = false
    private var rampStart: Double?
    private var rampSign = 0.0

    /// Two thresholds prevent a jittery signal from repeatedly crossing the boundary.
    /// After an overlong movement, require a return before accepting a new one.
    /// Track a bounded pre-threshold ramp inside the hysteresis band for onset
    /// timestamp accuracy only; `support` accumulates strictly from the first
    /// above-threshold observation so single-frame noise spikes stay rejected.
    mutating func observe(_ value: Double?, at t: Double, threshold: Double,
                          minimum: Double = 0.06, maximum: Double = 2,
                          allowCrossing: Bool = false, rampMax: Double = 0.22) -> Excursion? {
        guard let value, value.isFinite else { self = Cycle(); return nil }
        if abs(value) < threshold * 0.4 {
            let finished = active
            self = Cycle()
            if let finished, finished.support >= minimum, t - finished.start <= maximum { return finished }
            return nil
        }
        guard !blocked else { return nil }
        var crossed: Excursion?
        if let pending = active {
            if t - pending.start > maximum { self = Cycle(); blocked = true; return nil }
            if pending.peak * value > 0 {
                active?.add(value, time: t)
                return nil
            }
            // A quick head turn can cross center between video frames. The
            // previous half-cycle then ends as the opposing one starts.
            if allowCrossing && pending.support >= minimum { crossed = pending }
            active = nil
            rampStart = nil
            rampSign = 0
        }
        let sign = value > 0 ? 1.0 : -1.0
        if let start = rampStart, rampSign != sign || t - start > rampMax {
            rampStart = nil
            rampSign = 0
        }
        if abs(value) >= threshold {
            let start = rampStart ?? t
            active = Excursion(start: start, thresholdStart: t, peak: value, peakTime: t, support: 0)
            rampStart = nil
            rampSign = 0
        } else if rampStart == nil {
            rampStart = t
            rampSign = sign
        }
        return crossed
    }
}

/// Initial median followed by conservative adaptation near that reference.
/// Independent state per observable keeps partial measurements independent.
private struct Neutral {
    private var readings = [Double]()
    private var last = -Double.infinity
    private var start = 0.0
    private var base: Double?
    private(set) var mad = 0.0

    mutating func reference(_ value: Double?, at t: Double, band: Double) -> Double? {
        guard let value, value.isFinite else { return nil }
        let gap = t - last
        if let base {
            last = t
            if gap < 0.25, abs(value - base) < band {
                self.base = base + (value - base) * gap / 20
            }
            return base
        }
        if gap > 0.25 { readings.removeAll(keepingCapacity: true) }
        guard gap >= 0.025 else { return nil }
        last = t
        if readings.isEmpty { start = t }
        readings.append(value)
        if t - start < 1.15 || readings.count < 6 { return nil }
        readings.sort()
        let mid = (readings[(readings.count - 1) / 2] + readings[readings.count / 2]) / 2
        let deviations = readings.map { abs($0 - mid) }.sorted()
        mad = (deviations[(deviations.count - 1) / 2] + deviations[deviations.count / 2]) / 2
        base = mid
        readings = []
        return base
    }
}

private struct Blinks {
    private var left = Neutral()
    private var right = Neutral()
    private var cycle = Cycle()
    private var observationStart: Double?
    private var previous = -Double.infinity
    private var endings: [Double] = []
    private var lastDuration: Double?

    mutating func cancelPending() {
        cycle = Cycle()
    }

    mutating func measure(_ g: FaceGeometry, at t: Double, id: Int, data: inout FaceDynamics,
                          events: inout [MotionEvent]) {
        let l = left.reference(g.leftEye, at: t, band: 0.01)
        let r = right.reference(g.rightEye, at: t, band: 0.01)
        let gap = t - previous
        previous = t
        if gap > 0.115 || l == nil || r == nil {
            // Slow input can miss the entire closure. Do not turn low sample
            // coverage into a reading of zero blinks/min.
            observationStart = nil
            lastDuration = nil
            endings.removeAll(keepingCapacity: true)
            cycle = Cycle()
        }
        guard let l, let r, l >= 0.035, r >= 0.035,
              let a = g.leftEye, let b = g.rightEye else { return }
        data.blinkEligible = observationStart != nil && gap <= 0.115
        if observationStart == nil { observationStart = t }
        // Requiring the smaller closure of the two eyes rejects a unilateral
        // occlusion. Widening is not counted as a closure. Preserve the 52%
        // baseline floor and only raise it via calibration MAD when tracking is noisy.
        let change = min(0, 100 * (max(a / l, b / r) - 1))
        let noiseFloor = max(450 * left.mad / l, 450 * right.mad / r)
        let threshold = max(52.0, noiseFloor)
        if let blink = cycle.observe(change, at: t, threshold: threshold, minimum: 0.025, maximum: 0.5, rampMax: 0.16),
           t - blink.thresholdStart >= 0.055 {
            endings.append(t)
            lastDuration = (t - blink.start) * 1000
            events.append(blink.event(.blink, "Blink", id, t))
        }
        while let first = endings.first, first <= t - 30 { endings.removeFirst() }
        if !endings.isEmpty { data.blinkMS = lastDuration }
        if let start = observationStart, t - start >= 10 {
            data.blinkRate = Double(endings.count) * 60 / min(t - start, 30)
        }
    }
}

/// Private to one Rust track ID. Lifetime is explicitly bounded by the current
/// detections, and a missing observation cannot complete an earlier movement.
final class FacialTrack {
    private var blinks = Blinks()
    private var pitch = Neutral(), yaw = Neutral(), pupils = Neutral()
    private var lips = Neutral(), height = Neutral(), corners = Neutral()
    private var sideways: (start: Double, sign: FloatingPointSign, reported: Bool)?
    private var smileStart: Double?
    private var smileReported = false
    private var eyes = Neutral(), brows = Neutral()
    private var nod = Cycle(), turn = Cycle(), travel = Cycle()
    private var stretch = Cycle(), thinning = Cycle(), opening = Cycle()
    private var eyeDifference = Cycle(), browDifference = Cycle()
    private var previousTurn: Excursion?
    private var previousTurnEnd = -Double.infinity
    private var lastNodEnd = -Double.infinity
    private var lastNodSign = 0.0
    private var lastShakeEnd = -Double.infinity
    private(set) var last = -Double.infinity

    /// Cancel every in-progress movement cycle without discarding already
    /// calibrated neutral baselines for this track.
    func interrupt() {
        blinks.cancelPending()
        sideways = nil
        smileStart = nil
        smileReported = false
        nod = Cycle()
        turn = Cycle()
        travel = Cycle()
        stretch = Cycle()
        thinning = Cycle()
        opening = Cycle()
        eyeDifference = Cycle()
        browDifference = Cycle()
        previousTurn = nil
        previousTurnEnd = -Double.infinity
        lastNodEnd = -Double.infinity
        lastNodSign = 0
        lastShakeEnd = -Double.infinity
    }

    func measure(_ raw: FaceGeometry, at t: Double, id: Int, mouth: Double, mouthDelta: Double?,
                 events: inout [MotionEvent]) -> FaceDynamics {
        last = t
        let g = raw.validated()
        func difference(_ a: Double?, _ b: Double?, floor: Double) -> Double? {
            guard let a, let b, a.isFinite, b.isFinite, max(a, b) >= floor else { return nil }
            return 100 * abs(a - b) / max(a, b)
        }
        var data = FaceDynamics(yaw: g.yaw, pitch: g.pitch, roll: g.roll,
            eyeAsymmetry: difference(g.leftEye, g.rightEye, floor: 0.035),
            browAsymmetry: difference(g.leftBrow, g.rightBrow, floor: 0.06),
            lipWidth: g.lipWidth.map { $0 * 100 }, lipGap: (0...1).contains(mouth) ? mouth * 100 : nil)

        blinks.measure(g, at: t, id: id, data: &data, events: &events)
        func offset(_ value: Double?, _ base: Double?) -> Double? {
            guard let value, let base else { return nil }
            return value - base
        }
        let pitchDelta = offset(g.pitch, pitch.reference(g.pitch, at: t, band: 4))
        let yawDelta = offset(g.yaw, yaw.reference(g.yaw, at: t, band: 4))
        data.nodEligible = pitchDelta != nil
        data.shakeEligible = yawDelta != nil
        // A sustained change of head direction. Eye gaze and attention are unknown.
        if let delta = yawDelta, abs(delta) >= max(14, 4 * yaw.mad) {
            if sideways?.sign != delta.sign { sideways = (t, delta.sign, false) }
            if let run = sideways, !run.reported, t - run.start >= 0.4 {
                events.append(MotionEvent(track: id, start: run.start, end: t, label: "Head turned",
                                          change: delta, category: .headTurn))
                sideways?.reported = true
            }
        } else if sideways?.reported != true || abs(yawDelta ?? 0) < 8 {
            sideways = nil
        }
        let nodThreshold = max(10.0, 4.0 * pitch.mad / 0.9)
        if let nodding = nod.observe(pitchDelta.map { $0 / 0.9 }, at: t, threshold: nodThreshold, maximum: 1.5) {
            if !(nodding.start - lastNodEnd <= 0.22 && nodding.peak * lastNodSign < 0) {
                events.append(nodding.event(.headNod, "Head nod cue · % of 90°", id, t))
                lastNodEnd = t
                lastNodSign = nodding.peak > 0 ? 1 : -1
            }
        }
        if yawDelta == nil {
            previousTurn = nil
            previousTurnEnd = -Double.infinity
        }
        let shakeThreshold = max(12.0, 4.0 * yaw.mad / 0.9)
        if var turning = turn.observe(yawDelta.map { $0 / 0.9 }, at: t, threshold: shakeThreshold, maximum: 1.5,
                                      allowCrossing: true) {
            if turning.start - lastShakeEnd <= 0.45 {
                // Continuous multi-cycle shake bout: suppress duplicate markers.
                lastShakeEnd = t
                previousTurn = nil
                previousTurnEnd = -Double.infinity
            } else if let prev = previousTurn, prev.peak * turning.peak < 0,
                      t - prev.start <= 2.5, turning.start - previousTurnEnd <= 0.65 {
                if abs(prev.peak) > abs(turning.peak) {
                    turning.peak = prev.peak
                    turning.peakTime = prev.peakTime
                }
                events.append(MotionEvent(track: id, start: prev.start, end: t,
                    label: "Head shake cue · % of 90°", change: turning.peak, peakTime: turning.peakTime,
                    category: .headShake, recovery: t))
                previousTurn = nil
                previousTurnEnd = -Double.infinity
                lastShakeEnd = t
            } else {
                previousTurn = turning
                previousTurnEnd = t
            }
        }
        // Suppress the pupil cue while the head turns or the face is oblique.
        if let p = pitchDelta, let y = yawDelta, abs(p) <= 6, abs(y) <= 6,
           abs(g.yaw ?? 180) <= 22, abs(g.pitch ?? 180) <= 22 {
            data.pupilShift = offset(g.pupilOffset, pupils.reference(g.pupilOffset, at: t, band: 0.04)).map { $0 * 100 }
        }
        if let move = travel.observe(data.pupilShift, at: t, threshold: 10) {
            events.append(move.event(.pupilShift, "Pupil shift · % eye width", id, t))
        }
        let eyeDelta = offset(data.eyeAsymmetry, eyes.reference(data.eyeAsymmetry, at: t, band: 8))
        if let cycle = eyeDifference.observe(eyeDelta, at: t, threshold: 32), cycle.peak > 0 {
            events.append(cycle.event(.eyeAsymmetry, "Eye asymmetry · % larger side", id, t))
        }
        let browDelta = offset(data.browAsymmetry, brows.reference(data.browAsymmetry, at: t, band: 6))
        if let cycle = browDifference.observe(browDelta, at: t, threshold: 18), cycle.peak > 0 {
            events.append(cycle.event(.browAsymmetry, "Brow asymmetry · % larger side", id, t))
        }

        func change(_ value: Double?, _ base: Double?) -> Double? {
            guard let value, let base, base > 0.04 else { return nil }
            return 100 * (value / base - 1)
        }
        let widthChange = change(g.lipWidth, lips.reference(g.lipWidth, at: t, band: 0.025))
        // This is a candidate shape, never a happiness or agreement score.
        let liftBase = corners.reference(g.cornerLift, at: t, band: 0.012)
        if let lift = g.cornerLift, let liftBase, let widthChange,
           let yaw = g.yaw, abs(yaw) <= 22, let pitch = g.pitch, abs(pitch) <= 20,
           lift >= 0.025, lift - liftBase >= max(0.03, 4 * corners.mad),
           widthChange >= 8, (0...0.09).contains(mouth) {
            let start = smileStart ?? t
            smileStart = start
            if !smileReported, t - start >= 0.32 {
                events.append(MotionEvent(track: id, start: start, end: t, label: "Possible smile",
                    change: 100 * (lift - liftBase), category: .smileShape))
                smileReported = true
            }
        } else {
            smileStart = nil
            smileReported = false
        }
        if let wide = stretch.observe(widthChange, at: t, threshold: 15) {
            events.append(wide.event(.lipWidth, wide.peak > 0 ? "Lip widening" : "Lip narrowing", id, t))
        }
        // Thin outer contour with a closed inner aperture is a visible cue.
        // Geometry cannot determine the pressure applied by a person's lips.
        let closed = (0...0.025).contains(mouth) ? g.lipHeight : nil
        let smaller = change(closed, height.reference(closed, at: t, band: 0.015))
        if let thin = thinning.observe(smaller, at: t, threshold: 25, minimum: 0.12), thin.peak < 0 {
            events.append(thin.event(.lipThinning, "Lip thinning", id, t))
        }
        let large = (0...1).contains(mouth) ? mouthDelta.map { mouth >= 0.12 ? $0 : 0 } : nil
        if let cycle = opening.observe(large, at: t, threshold: 80, minimum: 1.2, maximum: 9), cycle.peak > 0 {
            events.append(cycle.event(.mouthOpeningCycle, "Mouth opening cycle", id, t))
        }
        return data
    }
}
