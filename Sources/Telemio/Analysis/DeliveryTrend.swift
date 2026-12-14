import Foundation

/// Compares microphone acoustics with earlier measurements on the same stream.
/// A voiced energy burst need not be a word, or even speech.
enum DeliveryTrend {
    struct Report: Equatable, Sendable {
        /// Smaller of the two sustained percentage changes, rounded to whole percent.
        let fasterPercent: Int?
        let narrowerPercent: Int?
    }

    private struct Window {
        var burstsPerSecond: Double?
        var pitchSpan: Double?
    }

    /// VoiceTrace stores complete 100 ms bins in source time. Work backwards
    /// from the last causal bin, stopping at the first capture discontinuity.
    static func analyze(mic: [VoicePoint], at now: Double) -> Report {
        let none = Report(fasterPercent: nil, narrowerPercent: nil)
        guard now.isFinite, now >= 0 else { return none }
        var lower = 0, end = mic.count
        while lower < end {
            let mid = lower + (end - lower) / 2
            if mic[mid].time <= now { lower = mid + 1 } else { end = mid }
        }
        guard end >= 250, now - mic[end - 1].time <= 0.3,
              mic[..<end].suffix(5).contains(where: { now - $0.time <= 0.5 && voiced($0) != nil })
        else { return none }

        var start = end
        while start > max(0, end - 1200) {
            let point = mic[start - 1]
            guard point.source == .microphone, point.time > now - 120, point.time >= 0, point.time <= now,
                  start == end || mic[start].follows(point),
                  point.flags == .digitalSilence ||
                    (point.flags.isEmpty && point.levelDB.map { $0.isFinite && $0 <= 0 } == true)
            else { break }
            start -= 1
        }
        guard end - start >= 250 else { return none }

        // Two current five-second windows, then at least three baseline
        // windows. Skip quiet stretches, but require recent reference data.
        let windows = stride(from: end, through: start + 50, by: -50).map {
            measure(mic[($0 - 50)..<$0])
        }
        // Both windows must exceed the relative and absolute thresholds
        // and twice the median absolute deviation of this microphone's history.
        func change(_ metric: KeyPath<Window, Double?>, baselineFloor: Double,
                    relative: Double, absolute: Double) -> Int? {
            let prior = windows.dropFirst(2)
            guard let a = windows[0][keyPath: metric], let b = windows[1][keyPath: metric],
                  prior.prefix(4).contains(where: { $0[keyPath: metric] != nil }) else { return nil }
            let reference = prior.compactMap { $0[keyPath: metric] }
            guard reference.count >= 3 else { return nil }
            let baseline = median(reference)
            let deviation = median(reference.map { abs($0 - baseline) })
            let difference = relative > 0 ? min(a, b) - baseline : baseline - max(a, b)
            guard baseline >= baselineFloor,
                  difference >= max(absolute, baseline * abs(relative), 2 * deviation) else { return nil }
            return Int((100 * difference / baseline).rounded())
        }
        return Report(
            fasterPercent: change(\.burstsPerSecond, baselineFloor: 1, relative: 0.30, absolute: 0.5),
            narrowerPercent: change(\.pitchSpan, baselineFloor: 2, relative: -0.35, absolute: 1)
        )
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    private static func voiced(_ point: VoicePoint) -> Double? {
        guard let level = point.levelDB, level > -45 else { return nil }
        return point.usablePitch
    }

    private static func measure(_ points: ArraySlice<VoicePoint>) -> Window {
        var pitches = [Double]()
        var peak: Double?, trough = Double.infinity
        var lastBurst: Int?, unvoiced = 0, intervals = 0, bins = 0
        for i in points.indices {
            let point = points[i]
            let hz = voiced(point)
            if let hz {
                pitches.append(hz)
                unvoiced = 0
            } else {
                unvoiced += 1
                if unvoiced >= 4 { lastBurst = nil }
            }

            // A 6 dB fall rearms the detector. Count the next 6 dB rise
            // only on voiced audio. A constant gain shift cancels out.
            let level = point.flags == .digitalSilence ? -Double.infinity : point.levelDB ?? -Double.infinity
            if let high = peak {
                if level > high - 6 {
                    if hz != nil { peak = max(high, level) }
                    continue
                }
                peak = nil
                trough = level
            }
            trough = min(trough, level)
            guard hz != nil, level >= trough + 6 else { continue }
            peak = level
            // Only complete within-phrase intervals contribute to either
            // count or duration. More talk time alone cannot increase rate.
            if let lastBurst, (2...10).contains(i - lastBurst) {
                intervals += 1
                bins += i - lastBurst
            }
            lastBurst = i
        }

        guard pitches.count >= 20 else { return Window() }
        pitches.sort()
        // Trim both tails before taking the span in semitones. Reject
        // implausibly wide spans, e.g. repeated octave-tracking errors.
        let trim = pitches.count / 10
        let span = 12 * log2(pitches[pitches.count - 1 - trim] / pitches[trim])
        let rate = intervals >= 4 && bins >= 24 ? 10 * Double(intervals) / Double(bins) : nil
        // Near-constant pitch without voiced bursts can be a steady tone.
        guard span <= 10, span >= 0.1 || rate != nil else { return Window() }
        return Window(burstsPerSecond: rate, pitchSpan: span)
    }
}
