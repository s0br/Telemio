import Foundation

/// Optional, stream-confined audit for the CLI. No waveform or individual
/// timestamps are retained. The decoded clock and delivery clock are observed
/// independently on opposite sides of the resampler.
final class AudioAudit {
    private static let rate = 16_000.0
    private var sourceEnd: Double?
    private var sourceStart: Double?
    private var sourceDuration = 0.0
    private var outputEnd: Double?
    private(set) var sampleCount = 0
    private(set) var sourceClockBreaks = 0
    private(set) var missingSamples = 0
    private(set) var nonFiniteSamples = 0
    private(set) var paddedOrDuplicatedSamples = 0
    private(set) var firstSampleTime: Double?

    var sourceSampleCount16k: Int {
        Int(floor(sourceDuration * Self.rate + 1e-5))
    }

    /// A fallback can only start before the first output. Discard any native
    /// input observations from the abandoned decode.
    func resetBeforeRetry() {
        precondition(sampleCount == 0)
        sourceStart = nil
        sourceEnd = nil
        sourceDuration = 0
        sourceClockBreaks = 0
    }

    func observeInput(count: Int, rate: Double, at start: Double) {
        guard count > 0, rate.isFinite, rate > 0, start.isFinite else {
            sourceClockBreaks += 1
            return
        }
        if let end = sourceEnd, abs(start - end) * rate >= 0.5 { sourceClockBreaks += 1 }
        let end = start + Double(count) / rate
        if end > 0 {
            if sourceStart == nil { sourceStart = max(0, start) }
            sourceDuration += end - max(0, start)
        }
        sourceEnd = end
    }

    /// Count samples outside the available source interval or overlapping
    /// already delivered time. Equal amplitudes (including silence) are valid.
    /// This cannot detect content substitutions at otherwise correct timestamps.
    func observeOutput(_ pcm: [Float], at start: Double) {
        guard !pcm.isEmpty else { return }
        sampleCount += pcm.count
        for value in pcm where !value.isFinite { nonFiniteSamples += 1 }
        guard start.isFinite, let lower = sourceStart, let upper = sourceEnd else {
            paddedOrDuplicatedSamples += pcm.count
            return
        }
        if firstSampleTime == nil { firstSampleTime = start }
        let previous = outputEnd ?? lower
        let offset = ((start - previous) * Self.rate).rounded()
        let end = start + Double(pcm.count) / Self.rate
        guard abs(offset) < Double(Int.max) else {
            paddedOrDuplicatedSamples += pcm.count
            return
        }
        missingSamples += max(0, Int(offset))
        let supported = max(0, min(end, upper) - max(start, previous))
        paddedOrDuplicatedSamples += pcm.count - min(pcm.count, Int((supported * Self.rate).rounded()))
        outputEnd = max(previous, end)
    }

    func fields(for points: [VoicePoint]) -> String {
        guard let firstSampleTime, let first = points.first, let last = points.last else { return "" }
        var breaks = 0
        for (index, point) in points.enumerated() {
            let expected = firstSampleTime + Double(index + 1) / 10
            if !point.time.isFinite || abs(point.time - expected) * Self.rate >= 0.5 { breaks += 1 }
        }
        return " pcmAuditVersion=1 sampleCount=\(sampleCount) sourceSampleCount16k=\(sourceSampleCount16k)"
            + " firstSampleTime=\(firstSampleTime) firstWindowEnd=\(first.time) lastWindowEnd=\(last.time)"
            + " sourceClockBreaks=\(sourceClockBreaks) windowClockBreaks=\(breaks)"
            + " missingSamples=\(missingSamples) nonFiniteSamples=\(nonFiniteSamples)"
            + " paddedOrDuplicatedSamples=\(paddedOrDuplicatedSamples)"
    }
}
