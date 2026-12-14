import CMotion

/// A measurement of the source mix. A periodic signal need not be speech.
struct VoicePoint: Sendable, Equatable {
    /// Kept on the Swift side. The native analyzer owns one PCM stream and
    /// cannot determine the capture source or identify a person.
    enum Source: Hashable, Sendable {
        case unspecified
        case file(track: Int)
        case application
        case microphone
    }

    let time: Double
    let pitchHz: Double?
    let levelDB: Double?
    var jitterPercent: Double?
    var shimmerPercent: Double?
    var harmonicityDB: Double?
    var spectrum: [Float]?
    struct Flags: OptionSet, Sendable {
        let rawValue: UInt32
        static let digitalSilence = Self(rawValue: 1)
        static let clipped = Self(rawValue: 2)
        static let invalid = Self(rawValue: 4)
    }
    var flags: Flags = []
    /// Sub-window active energy bounds (source seconds inside [time - 0.1, time])
    /// measured at the -46 dBFS quiet floor from the same 1600-sample window.
    /// Nil for wholly quiet/invalid windows or synthetic points without raw PCM.
    var activeStart: Double? = nil
    var activeEnd: Double? = nil
    var source: Source = .unspecified

    /// A new 100 ms window is continuous only on the same clock. This uses
    /// sample timestamps after conversion, not callback scheduling timestamps.
    func follows(_ previous: VoicePoint) -> Bool {
        source == previous.source && abs(time - previous.time - 0.1) <= 0.002000001
    }

    var usablePitch: Double? {
        guard flags.isEmpty, let pitchHz, pitchHz.isFinite, (65...400).contains(pitchHz) else { return nil }
        return pitchHz
    }

    /// Zero energy has no finite dBFS value but is usable for a quiet interval.
    /// Missing packets and corrupt input must break an interval.
    func quiet(below floor: Double) -> Bool? {
        guard !flags.contains(.invalid), !flags.contains(.clipped) else { return nil }
        if flags.contains(.digitalSilence) { return true }
        guard let levelDB, levelDB.isFinite else { return nil }
        return levelDB <= floor
    }

    /// Refined trailing silence onset inside [time - 0.1, time] when this window
    /// transitions from active audio to quiet, falling back to `time`.
    var refinedQuietStart: Double {
        let start = max(0, time - 0.1)
        guard let activeEnd, activeEnd.isFinite, activeEnd >= start - 1e-6, activeEnd <= time + 1e-6 else {
            return time
        }
        return min(time, max(start, activeEnd))
    }

    /// Refined leading silence end inside [time - 0.1, time] when this window
    /// transitions from quiet to active audio, falling back to `max(0, time - 0.1)`.
    var refinedQuietEnd: Double {
        let start = max(0, time - 0.1)
        guard let activeStart, activeStart.isFinite, activeStart >= start - 1e-6, activeStart <= time + 1e-6 else {
            return start
        }
        return min(time, max(start, activeStart))
    }
}

/// Own one instance per serial 16 kHz mono PCM stream. Replace on seek.
final class VoiceEngine {
    private static let sampleRate = 16_000.0
    private static let windowSize = Int(TELEMIO_VOICE_WINDOW)
    private static let jitter = 0.002
    private static let quietFloorDB = -46.0
    private static let quietFloorEnergy = 2.51188643150958e-5 // 10^(-46 / 10)

    private let state = telemio_voice_create()!
    private var window = [Float](repeating: 0, count: Int(TELEMIO_VOICE_WINDOW))
    private var used = 0
    private var lastStart = -1.0
    private var expected = 0.0
    private var origin = 0.0
    private var segmentSamples = 0
    private let source: VoicePoint.Source

    init(source: VoicePoint.Source = .unspecified) {
        self.source = source
    }

    deinit { telemio_voice_destroy(state) }

    /// Supply the timestamp of the first sample. Only complete, contiguous
    /// 100 ms windows are returned, stamped at their end to avoid lookahead.
    func push(_ samples: [Float], at start: Double) -> [VoicePoint] {
        guard !samples.isEmpty else { return [] }
        let capacity = (samples.count - 1) / Self.windowSize + 1
        var values = Array(repeating: TelemioVoicePoint(), count: capacity)
        let count = telemio_voice_push(state, start, samples, samples.count, &values, capacity)

        // Mirror telemio_voice_push's exact window framing to extract 1 ms
        // sub-window energy boundaries without modifying the C ABI v1 struct.
        var bounds: [(start: Double?, end: Double?)] = []
        if start.isFinite, start >= 0, start > lastStart,
           start >= expected - Self.jitter, start + 1.0 / Self.sampleRate != start {
            if lastStart < 0 || start > expected + Self.jitter {
                used = 0
                origin = start
                segmentSamples = 0
            }
            segmentSamples += samples.count
            expected = origin + Double(segmentSamples) / Self.sampleRate
            lastStart = start
            bounds.reserveCapacity(count)
            var read = 0
            while read < samples.count {
                let take = min(samples.count - read, Self.windowSize - used)
                window.replaceSubrange(used..<(used + take), with: samples[read..<(read + take)])
                used += take
                read += take
                if used == Self.windowSize {
                    let idx = bounds.count
                    let endTime = idx < count ? values[idx].time : (start + Double(read) / Self.sampleRate)
                    bounds.append(Self.activeBounds(window, windowEnd: endTime))
                    used = 0
                }
            }
        }

        let alignedBounds = bounds.count == count
        return (0..<count).map { index in
            let value = values[index]
            let bands = value.spectrum
            let spectrum: [Float]? = bands.0.isFinite ?
                [bands.0, bands.1, bands.2, bands.3, bands.4, bands.5,
                 bands.6, bands.7, bands.8, bands.9, bands.10, bands.11] : nil
            let flags = VoicePoint.Flags(rawValue: value.flags)
            let levelDB = value.levelDB.isFinite ? value.levelDB : nil
            let attachBounds = alignedBounds
                && !flags.contains(.digitalSilence)
                && !flags.contains(.invalid)
                && (levelDB.map { $0 > Self.quietFloorDB } ?? false)
            return VoicePoint(time: value.time, pitchHz: value.pitchHz.isFinite ? value.pitchHz : nil,
                              levelDB: levelDB,
                              jitterPercent: value.jitterPercent.isFinite ? value.jitterPercent : nil,
                              shimmerPercent: value.shimmerPercent.isFinite ? value.shimmerPercent : nil,
                              harmonicityDB: value.harmonicityDB.isFinite ? value.harmonicityDB : nil,
                              spectrum: spectrum, flags: flags,
                              activeStart: attachBounds ? bounds[index].start : nil,
                              activeEnd: attachBounds ? bounds[index].end : nil,
                              source: source)
        }
    }

    /// Locate the first and last 1 ms (16-sample) active sub-frames above -46 dBFS
    /// inside a completed 100 ms window. Uses the lowest-variance 5 ms block to
    /// estimate DC so fractional low-frequency cycles cannot bias quiet regions.
    private static func activeBounds(_ samples: [Float], windowEnd: Double) -> (start: Double?, end: Double?) {
        var sum = 0.0
        for sample in samples {
            guard sample.isFinite else { return (nil, nil) }
            sum += Double(sample)
        }
        let windowMean = sum / Double(windowSize)
        var bestVariance = Double.infinity
        var bestMean = windowMean
        for block in 0..<20 {
            let offset = block * 80
            var m = 0.0
            for i in offset..<(offset + 80) { m += Double(samples[i]) }
            m /= 80.0
            var v = 0.0
            for i in offset..<(offset + 80) {
                let d = Double(samples[i]) - m
                v += d * d
            }
            v /= 80.0
            if v < bestVariance {
                bestVariance = v
                bestMean = m
            }
        }
        let dc = bestVariance < 1e-5 ? bestMean : windowMean

        var firstActive: Int?
        var lastActive: Int?
        for bin in 0..<100 {
            let offset = bin * 16
            var energy = 0.0
            for i in offset..<(offset + 16) {
                let d = Double(samples[i]) - dc
                energy += d * d
            }
            if energy / 16.0 > quietFloorEnergy {
                if firstActive == nil { firstActive = bin }
                lastActive = bin
            }
        }
        guard let firstActive, let lastActive else { return (nil, nil) }
        let windowStart = max(0, windowEnd - 0.1)
        let activeStart = firstActive == 0 ? windowStart : min(windowEnd, windowStart + Double(firstActive) * 0.001)
        let activeEnd = lastActive == 99 ? windowEnd : min(windowEnd, windowStart + Double(lastActive + 1) * 0.001)
        return (activeStart, activeEnd)
    }
}
