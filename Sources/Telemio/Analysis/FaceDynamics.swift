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
    @inline(__always)
    func validated() -> Self {
        @inline(__always)
        func valid(_ v: Double?, _ lo: Double, _ hi: Double) -> Double? {
            guard let v, v >= lo && v <= hi else { return nil }
            return v
        }
        return Self(yaw: valid(yaw, -180, 180), pitch: valid(pitch, -180, 180),
                    roll: valid(roll, -180, 180), leftEye: valid(leftEye, 0, 1),
                    rightEye: valid(rightEye, 0, 1), leftBrow: valid(leftBrow, 0, 1),
                    rightBrow: valid(rightBrow, 0, 1), lipWidth: valid(lipWidth, 0, 2),
                    lipHeight: valid(lipHeight, 0, 1), cornerLift: valid(cornerLift, -0.35, 0.35),
                    pupilOffset: valid(pupilOffset, -0.5, 0.5))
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
    private var hasActive = false
    private var blocked = false
    private var hasRamp = false
    private var exStart = 0.0
    private var exThresholdStart = 0.0
    private var exPeak = 0.0
    private var exPeakTime = 0.0
    private var exSupport = 0.0
    private var rampStart = 0.0
    private var rampSign = 0.0

    @inline(__always)
    mutating func reset() {
        if hasActive || blocked || hasRamp {
            hasActive = false
            blocked = false
            hasRamp = false
            rampSign = 0
        }
    }

    /// Two thresholds prevent a jittery signal from repeatedly crossing the boundary.
    /// After an overlong movement, require a return before accepting a new one.
    /// Track a bounded pre-threshold ramp inside the hysteresis band for onset
    /// timestamp accuracy only; `support` accumulates strictly from the first
    /// above-threshold observation so single-frame noise spikes stay rejected.
    @inline(__always)
    mutating func observe(_ value: Double?, at t: Double, threshold: Double,
                          minimum: Double = 0.06, maximum: Double = 2,
                          allowCrossing: Bool = false, rampMax: Double = 0.22) -> Excursion? {
        guard let value, value.isFinite else { reset(); return nil }
        return observeFinite(value, at: t, threshold: threshold, minimum: minimum,
                             maximum: maximum, allowCrossing: allowCrossing, rampMax: rampMax)
    }

    @inline(__always)
    mutating func observeFinite(_ value: Double, at t: Double, threshold: Double,
                                minimum: Double = 0.06, maximum: Double = 2,
                                allowCrossing: Bool = false, rampMax: Double = 0.22) -> Excursion? {
        if abs(value) < threshold * 0.4 {
            if !hasActive {
                if blocked || hasRamp {
                    blocked = false
                    hasRamp = false
                    rampSign = 0
                }
                return nil
            }
            let finished = Excursion(start: exStart, thresholdStart: exThresholdStart,
                                     peak: exPeak, peakTime: exPeakTime, support: exSupport)
            hasActive = false
            blocked = false
            hasRamp = false
            rampSign = 0
            if finished.support >= minimum && t - finished.start <= maximum { return finished }
            return nil
        }
        return observeAboveBand(value, at: t, threshold: threshold, minimum: minimum,
                                maximum: maximum, allowCrossing: allowCrossing, rampMax: rampMax)
    }

    @inline(never)
    private mutating func observeAboveBand(_ value: Double, at t: Double, threshold: Double,
                                           minimum: Double, maximum: Double,
                                           allowCrossing: Bool, rampMax: Double) -> Excursion? {
        guard !blocked else { return nil }
        var crossed: Excursion?
        if hasActive {
            if t - exStart > maximum {
                hasActive = false
                hasRamp = false
                rampSign = 0
                blocked = true
                return nil
            }
            if exPeak * value > 0 {
                if abs(value) > abs(exPeak) {
                    exPeak = value
                    exPeakTime = t
                }
                exSupport = t - exThresholdStart
                return nil
            }
            // A quick head turn can cross center between video frames. The
            // previous half-cycle then ends as the opposing one starts.
            if allowCrossing && exSupport >= minimum {
                crossed = Excursion(start: exStart, thresholdStart: exThresholdStart,
                                    peak: exPeak, peakTime: exPeakTime, support: exSupport)
            }
            hasActive = false
            hasRamp = false
            rampSign = 0
        }
        let sign = value > 0 ? 1.0 : -1.0
        if hasRamp && (rampSign != sign || t - rampStart > rampMax) {
            hasRamp = false
            rampSign = 0
        }
        if abs(value) >= threshold {
            exStart = hasRamp ? rampStart : t
            exThresholdStart = t
            exPeak = value
            exPeakTime = t
            exSupport = 0
            hasActive = true
            hasRamp = false
            rampSign = 0
        } else if !hasRamp {
            rampStart = t
            rampSign = sign
            hasRamp = true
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
    private var base = 0.0
    private var hasBase = false
    private(set) var mad = 0.0

    @inline(__always)
    mutating func reference(_ value: Double?, at t: Double, band: Double) -> Double? {
        guard let value, value.isFinite else { return nil }
        return referenceFinite(value, at: t, band: band)
    }

    @inline(__always)
    mutating func referenceFinite(_ value: Double, at t: Double, band: Double) -> Double? {
        if hasBase {
            let gap = t - last
            last = t
            let b = base
            if gap < 0.25 && abs(value - b) < band {
                base = b + (value - b) * gap / 20
            }
            return b
        }
        return calibrate(value, at: t)
    }

    @inline(never)
    private mutating func calibrate(_ value: Double, at t: Double) -> Double? {
        let gap = t - last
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
        hasBase = true
        readings = []
        return mid
    }
}

private struct Blinks {
    private var left = Neutral()
    private var right = Neutral()
    private var cycle = Cycle()
    private var observationStart: Double?
    private var previous = -Double.infinity
    private var endings: [Double] = []
    private var head = 0
    private var lastDuration: Double?

    mutating func cancelPending() {
        cycle.reset()
    }

    @inline(__always)
    mutating func measure(leftEye: Double?, rightEye: Double?, at t: Double, id: Int, data: inout FaceDynamics,
                          events: inout [MotionEvent]) {
        let l = leftEye.flatMap { left.referenceFinite($0, at: t, band: 0.01) }
        let r = rightEye.flatMap { right.referenceFinite($0, at: t, band: 0.01) }
        let gap = t - previous
        previous = t
        if gap > 0.115 || l == nil || r == nil {
            // Slow input can miss the entire closure. Do not turn low sample
            // coverage into a reading of zero blinks/min.
            observationStart = nil
            lastDuration = nil
            if !endings.isEmpty {
                endings.removeAll(keepingCapacity: true)
                head = 0
            }
            cycle.reset()
        }
        guard let l, let r, l >= 0.035, r >= 0.035,
              let a = leftEye, let b = rightEye else { return }
        data.blinkEligible = observationStart != nil && gap <= 0.115
        if observationStart == nil { observationStart = t }
        // Requiring the smaller closure of the two eyes rejects a unilateral
        // occlusion. Widening is not counted as a closure. Preserve the 52%
        // baseline floor and only raise it via calibration MAD when tracking is noisy.
        let change = min(0, 100 * (max(a / l, b / r) - 1))
        let threshold: Double
        if left.mad == 0 && right.mad == 0 {
            threshold = 52.0
        } else {
            let noiseFloor = max(450 * left.mad / l, 450 * right.mad / r)
            threshold = max(52.0, noiseFloor)
        }
        if let blink = cycle.observeFinite(change, at: t, threshold: threshold, minimum: 0.025, maximum: 0.5, rampMax: 0.16),
           t - blink.thresholdStart >= 0.055 {
            endings.append(t)
            lastDuration = (t - blink.start) * 1000
            events.append(blink.event(.blink, "Blink", id, t))
        }
        let cutoff = t - 30
        while head < endings.count && endings[head] <= cutoff { head &+= 1 }
        if head >= 16 && head &* 2 >= endings.count {
            endings.removeFirst(head)
            head = 0
        }
        let activeCount = endings.count &- head
        if activeCount > 0 { data.blinkMS = lastDuration }
        if let start = observationStart, t - start >= 10 {
            data.blinkRate = Double(activeCount) * 60 / min(t - start, 30)
        }
    }
}

/// Private to one Rust track ID. Lifetime is explicitly bounded by the current
/// detections, and a missing observation cannot complete an earlier movement.
final class FacialTrack {
    // Grouping mutable fields in one struct reduces Swift class exclusivity checks
    // from ~20 per frame to 1.
    private struct State {
        var blinks = Blinks()
        var pitch = Neutral(), yaw = Neutral(), pupils = Neutral()
        var lips = Neutral(), height = Neutral(), corners = Neutral()
        var sideways: (start: Double, sign: FloatingPointSign, reported: Bool)?
        var smileStart: Double?
        var smileReported = false
        var eyes = Neutral(), brows = Neutral()
        var nod = Cycle(), turn = Cycle(), travel = Cycle()
        var stretch = Cycle(), thinning = Cycle(), opening = Cycle()
        var eyeDifference = Cycle(), browDifference = Cycle()
        var previousTurn: Excursion?
        var previousTurnEnd = -Double.infinity
        var lastNodEnd = -Double.infinity
        var lastNodSign = 0.0
        var lastShakeEnd = -Double.infinity
        var last = -Double.infinity

        mutating func interrupt() {
            blinks.cancelPending()
            sideways = nil
            smileStart = nil
            smileReported = false
            nod.reset()
            turn.reset()
            travel.reset()
            stretch.reset()
            thinning.reset()
            opening.reset()
            eyeDifference.reset()
            browDifference.reset()
            previousTurn = nil
            previousTurnEnd = -Double.infinity
            lastNodEnd = -Double.infinity
            lastNodSign = 0
            lastShakeEnd = -Double.infinity
        }

        mutating func measure(_ raw: FaceGeometry, at t: Double, id: Int, mouth: Double, mouthDelta: Double?,
                              events: inout [MotionEvent]) -> FaceDynamics {
            last = t
            @inline(__always)
            func valid(_ v: Double?, _ lo: Double, _ hi: Double) -> Double? {
                guard let v, v >= lo && v <= hi else { return nil }
                return v
            }
            let gYaw = valid(raw.yaw, -180, 180)
            let gPitch = valid(raw.pitch, -180, 180)
            let gRoll = valid(raw.roll, -180, 180)
            let gLeftEye = valid(raw.leftEye, 0, 1)
            let gRightEye = valid(raw.rightEye, 0, 1)
            let gLeftBrow = valid(raw.leftBrow, 0, 1)
            let gRightBrow = valid(raw.rightBrow, 0, 1)
            let gLipWidth = valid(raw.lipWidth, 0, 2)
            let gLipHeight = valid(raw.lipHeight, 0, 1)
            let gCornerLift = valid(raw.cornerLift, -0.35, 0.35)
            let gPupilOffset = valid(raw.pupilOffset, -0.5, 0.5)

            @inline(__always)
            func difference(_ a: Double?, _ b: Double?, floor: Double) -> Double? {
                guard let a, let b else { return nil }
                let m = max(a, b)
                guard m >= floor else { return nil }
                return 100 * abs(a - b) / m
            }
            let eyeAsym = difference(gLeftEye, gRightEye, floor: 0.035)
            let browAsym = difference(gLeftBrow, gRightBrow, floor: 0.06)
            let mouthValid = mouth >= 0 && mouth <= 1
            var data = FaceDynamics(yaw: gYaw, pitch: gPitch, roll: gRoll,
                eyeAsymmetry: eyeAsym,
                browAsymmetry: browAsym,
                lipWidth: gLipWidth.map { $0 * 100 }, lipGap: mouthValid ? mouth * 100 : nil)

            blinks.measure(leftEye: gLeftEye, rightEye: gRightEye, at: t, id: id, data: &data, events: &events)

            let pitchDelta: Double?
            if let v = gPitch, let b = pitch.referenceFinite(v, at: t, band: 4) {
                pitchDelta = v - b
            } else {
                pitchDelta = nil
            }
            let yawDelta: Double?
            if let v = gYaw, let b = yaw.referenceFinite(v, at: t, band: 4) {
                yawDelta = v - b
            } else {
                yawDelta = nil
            }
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
            let nodThreshold = pitch.mad == 0 ? 10.0 : max(10.0, 4.0 * pitch.mad / 0.9)
            let nodding: Excursion?
            if let p = pitchDelta {
                nodding = nod.observeFinite(p / 0.9, at: t, threshold: nodThreshold, maximum: 1.5)
            } else {
                nod.reset()
                nodding = nil
            }
            if let nodding {
                if !(nodding.start - lastNodEnd <= 0.22 && nodding.peak * lastNodSign < 0) {
                    events.append(nodding.event(.headNod, "Head nod cue · % of 90°", id, t))
                    lastNodEnd = t
                    lastNodSign = nodding.peak > 0 ? 1 : -1
                }
            }
            let shakeThreshold = yaw.mad == 0 ? 12.0 : max(12.0, 4.0 * yaw.mad / 0.9)
            let turningRaw: Excursion?
            if let y = yawDelta {
                turningRaw = turn.observeFinite(y / 0.9, at: t, threshold: shakeThreshold, maximum: 1.5, allowCrossing: true)
            } else {
                previousTurn = nil
                previousTurnEnd = -Double.infinity
                turn.reset()
                turningRaw = nil
            }
            if var turning = turningRaw {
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
               abs(gYaw ?? 180) <= 22, abs(gPitch ?? 180) <= 22,
               let po = gPupilOffset, let pb = pupils.referenceFinite(po, at: t, band: 0.04) {
                let shift = (po - pb) * 100
                data.pupilShift = shift
                if let move = travel.observeFinite(shift, at: t, threshold: 10) {
                    events.append(move.event(.pupilShift, "Pupil shift · % eye width", id, t))
                }
            } else {
                travel.reset()
            }
            if let ea = eyeAsym, let eb = eyes.referenceFinite(ea, at: t, band: 8) {
                if let cycle = eyeDifference.observeFinite(ea - eb, at: t, threshold: 32), cycle.peak > 0 {
                    events.append(cycle.event(.eyeAsymmetry, "Eye asymmetry · % larger side", id, t))
                }
            } else {
                eyeDifference.reset()
            }
            if let ba = browAsym, let bb = brows.referenceFinite(ba, at: t, band: 6) {
                if let cycle = browDifference.observeFinite(ba - bb, at: t, threshold: 18), cycle.peak > 0 {
                    events.append(cycle.event(.browAsymmetry, "Brow asymmetry · % larger side", id, t))
                }
            } else {
                browDifference.reset()
            }

            let widthChange: Double?
            if let lw = gLipWidth, let lb = lips.referenceFinite(lw, at: t, band: 0.025), lb > 0.04 {
                widthChange = 100 * (lw / lb - 1)
            } else {
                widthChange = nil
            }
            // This is a candidate shape, never a happiness or agreement score.
            let liftBase: Double? = gCornerLift.flatMap { corners.referenceFinite($0, at: t, band: 0.012) }
            if let lift = gCornerLift, let liftBase, let widthChange,
               let yaw = gYaw, abs(yaw) <= 22, let pitch = gPitch, abs(pitch) <= 20,
               lift >= 0.025, lift - liftBase >= max(0.03, 4 * corners.mad),
               widthChange >= 8, mouth >= 0 && mouth <= 0.09 {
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
            if let wc = widthChange {
                if let wide = stretch.observeFinite(wc, at: t, threshold: 15) {
                    events.append(wide.event(.lipWidth, wide.peak > 0 ? "Lip widening" : "Lip narrowing", id, t))
                }
            } else {
                stretch.reset()
            }
            // Thin outer contour with a closed inner aperture is a visible cue.
            // Geometry cannot determine the pressure applied by a person's lips.
            if mouth >= 0 && mouth <= 0.025, let lh = gLipHeight,
               let hb = height.referenceFinite(lh, at: t, band: 0.015), hb > 0.04 {
                if let thin = thinning.observeFinite(100 * (lh / hb - 1), at: t, threshold: 25, minimum: 0.12), thin.peak < 0 {
                    events.append(thin.event(.lipThinning, "Lip thinning", id, t))
                }
            } else {
                thinning.reset()
            }
            let large = mouthValid ? mouthDelta.map { mouth >= 0.12 ? $0 : 0 } : nil
            if let cycle = opening.observe(large, at: t, threshold: 80, minimum: 1.2, maximum: 9), cycle.peak > 0 {
                events.append(cycle.event(.mouthOpeningCycle, "Mouth opening cycle", id, t))
            }
            return data
        }
    }

    private var state = State()
    var last: Double { state.last }

    /// Cancel every in-progress movement cycle without discarding already
    /// calibrated neutral baselines for this track.
    func interrupt() {
        state.interrupt()
    }

    func measure(_ raw: FaceGeometry, at t: Double, id: Int, mouth: Double, mouthDelta: Double?,
                 events: inout [MotionEvent]) -> FaceDynamics {
        state.measure(raw, at: t, id: id, mouth: mouth, mouthDelta: mouthDelta, events: &events)
    }
}
