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
    private var outputScratch: [TelemioVoicePoint] = []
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
        if outputScratch.count < capacity {
            outputScratch = Array(repeating: TelemioVoicePoint(), count: capacity)
        }
        let count = telemio_voice_push(state, start, samples, samples.count, &outputScratch, capacity)

        // Mirror telemio_voice_push's exact window framing to extract 1 ms
        // sub-window energy boundaries without modifying the C ABI v1 struct,
        // skipping silent/invalid/quiet windows already classified by Rust.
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
            samples.withUnsafeBufferPointer { sBuf in
                guard let sBase = sBuf.baseAddress else { return }
                var read = 0
                while read < samples.count {
                    let remaining = samples.count - read
                    if used == 0 && remaining >= Self.windowSize {
                        let idx = bounds.count
                        let needBounds = idx < count && Self.needsActiveBounds(outputScratch[idx])
                        if needBounds {
                            bounds.append(Self.activeBounds(sBase.advanced(by: read), windowEnd: outputScratch[idx].time))
                        } else {
                            bounds.append((nil, nil))
                        }
                        read += Self.windowSize
                    } else {
                        let take = min(remaining, Self.windowSize - used)
                        window.withUnsafeMutableBufferPointer { wBuf in
                            wBuf.baseAddress!.advanced(by: used).update(from: sBase.advanced(by: read), count: take)
                        }
                        used += take
                        read += take
                        if used == Self.windowSize {
                            let idx = bounds.count
                            let needBounds = idx < count && Self.needsActiveBounds(outputScratch[idx])
                            if needBounds {
                                window.withUnsafeBufferPointer { wBuf in
                                    bounds.append(Self.activeBounds(wBuf.baseAddress!, windowEnd: outputScratch[idx].time))
                                }
                            } else {
                                bounds.append((nil, nil))
                            }
                            used = 0
                        }
                    }
                }
            }
        }

        let alignedBounds = bounds.count == count
        var points: [VoicePoint] = []
        points.reserveCapacity(count)
        for index in 0..<count {
            let value = outputScratch[index]
            let bands = value.spectrum
            let spectrum: [Float]? = bands.0.isFinite ?
                [bands.0, bands.1, bands.2, bands.3, bands.4, bands.5,
                 bands.6, bands.7, bands.8, bands.9, bands.10, bands.11] : nil
            let flags = VoicePoint.Flags(rawValue: value.flags)
            let levelDB = value.levelDB.isFinite ? value.levelDB : nil
            let attachBounds = alignedBounds && Self.needsActiveBounds(value)
            points.append(VoicePoint(time: value.time, pitchHz: value.pitchHz.isFinite ? value.pitchHz : nil,
                                     levelDB: levelDB,
                                     jitterPercent: value.jitterPercent.isFinite ? value.jitterPercent : nil,
                                     shimmerPercent: value.shimmerPercent.isFinite ? value.shimmerPercent : nil,
                                     harmonicityDB: value.harmonicityDB.isFinite ? value.harmonicityDB : nil,
                                     spectrum: spectrum, flags: flags,
                                     activeStart: attachBounds ? bounds[index].start : nil,
                                     activeEnd: attachBounds ? bounds[index].end : nil,
                                     source: source))
        }
        return points
    }

    @inline(__always)
    private static func needsActiveBounds(_ value: TelemioVoicePoint) -> Bool {
        let flags = VoicePoint.Flags(rawValue: value.flags)
        return !flags.contains(.digitalSilence)
            && !flags.contains(.invalid)
            && value.levelDB.isFinite
            && value.levelDB > quietFloorDB
    }

    /// Locate the first and last 1 ms (16-sample) active sub-frames above -46 dBFS
    /// inside a completed 100 ms window. Uses the lowest-variance 5 ms block to
    /// estimate DC so fractional low-frequency cycles cannot bias quiet regions.
    private static func activeBounds(_ base: UnsafePointer<Float>, windowEnd: Double) -> (start: Double?, end: Double?) {
        var totalSum = 0.0
        var bestVariance = Double.infinity
        var bestMean = 0.0
        for block in 0..<20 {
            let p = base.advanced(by: block * 80)
            var sumV0 = SIMD4<Double>.zero
            var sumV1 = SIMD4<Double>.zero
            var i = 0
            while i < 80 {
                sumV0 += SIMD4<Double>(Double(p[i]), Double(p[i + 1]), Double(p[i + 2]), Double(p[i + 3]))
                sumV1 += SIMD4<Double>(Double(p[i + 4]), Double(p[i + 5]), Double(p[i + 6]), Double(p[i + 7]))
                i += 8
            }
            let s4 = sumV0 + sumV1
            let blockSum = (s4[0] + s4[1]) + (s4[2] + s4[3])
            guard blockSum.isFinite else { return (nil, nil) }
            totalSum += blockSum
            let m = blockSum * (1.0 / 80.0)
            let mVec = SIMD4<Double>(repeating: m)
            var varV0 = SIMD4<Double>.zero
            var varV1 = SIMD4<Double>.zero
            i = 0
            while i < 80 {
                let d0 = SIMD4<Double>(Double(p[i]), Double(p[i + 1]), Double(p[i + 2]), Double(p[i + 3])) - mVec
                let d1 = SIMD4<Double>(Double(p[i + 4]), Double(p[i + 5]), Double(p[i + 6]), Double(p[i + 7])) - mVec
                varV0.addProduct(d0, d0)
                varV1.addProduct(d1, d1)
                i += 8
            }
            let v4 = varV0 + varV1
            let v = ((v4[0] + v4[1]) + (v4[2] + v4[3])) * (1.0 / 80.0)
            if v < bestVariance {
                bestVariance = v
                bestMean = m
            }
        }
        let windowMean = totalSum * (1.0 / Double(windowSize))
        let dc = bestVariance < 1e-5 ? bestMean : windowMean
        let dcVec = SIMD4<Double>(repeating: dc)
        let threshold = quietFloorEnergy * 16.0

        @inline(__always)
        func isActiveBin(_ bin: Int) -> Bool {
            let p = base.advanced(by: bin * 16)
            var e0 = SIMD4<Double>.zero
            var e1 = SIMD4<Double>.zero
            let d0 = SIMD4<Double>(Double(p[0]), Double(p[1]), Double(p[2]), Double(p[3])) - dcVec
            let d1 = SIMD4<Double>(Double(p[4]), Double(p[5]), Double(p[6]), Double(p[7])) - dcVec
            let d2 = SIMD4<Double>(Double(p[8]), Double(p[9]), Double(p[10]), Double(p[11])) - dcVec
            let d3 = SIMD4<Double>(Double(p[12]), Double(p[13]), Double(p[14]), Double(p[15])) - dcVec
            e0.addProduct(d0, d0)
            e1.addProduct(d1, d1)
            e0.addProduct(d2, d2)
            e1.addProduct(d3, d3)
            let s4 = e0 + e1
            return ((s4[0] + s4[1]) + (s4[2] + s4[3])) > threshold
        }

        // Scan inward from both ends so continuous speech inspects only 2 bins instead of 100.
        var firstActive: Int?
        for bin in 0..<100 where isActiveBin(bin) {
            firstActive = bin
            break
        }
        guard let first = firstActive else { return (nil, nil) }
        var last = first
        for bin in stride(from: 99, to: first, by: -1) where isActiveBin(bin) {
            last = bin
            break
        }
        let windowStart = max(0, windowEnd - 0.1)
        let activeStart = first == 0 ? windowStart : min(windowEnd, windowStart + Double(first) * 0.001)
        let activeEnd = last == 99 ? windowEnd : min(windowEnd, windowStart + Double(last + 1) * 0.001)
        return (activeStart, activeEnd)
    }
}
