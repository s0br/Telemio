import Foundation

/// Timestamps are relative to this source. Windows with no pitch remain gaps in the trace.
struct VoiceTrace: Sendable {
    private(set) var points: [VoicePoint] = []
    private var quietRun = QuietRun()
    private(set) var quietMoments: [ReplayMoment] = []

    mutating func append(_ samples: [VoicePoint], live: Bool = false) {
        for point in samples where point.time.isFinite && point.time >= 0 {
            if let last = points.last, point.time <= last.time { continue }
            if !live, let cue = quietRun.consume(point) { quietMoments.append(cue) }
            points.append(point)
        }
        if live && points.count > 1_320 { points.removeFirst(points.count - 1_200) }
    }

    func recent(at now: Double, span: Double = 12) -> [VoicePoint] {
        guard now.isFinite && span > 0 else { return [] }
        func through(_ t: Double) -> Int {
            var lo = 0, hi = points.count
            while lo < hi {
                let middle = (lo + hi) / 2
                if points[middle].time <= t { lo = middle + 1 } else { hi = middle }
            }
            return lo
        }
        return Array(points[through(now - span)..<through(now)])
    }

    /// Use only complete 100 ms windows contained in the caption time range.
    /// No face assignment, speaker inference or substitution for missing values.
    func summary(from start: Double, to end: Double) -> String? {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
        let range = recent(at: end, span: end - start).filter { $0.time - 0.1 >= start - 0.000001 }
        let pitches = range.compactMap(\.usablePitch).filter(\.isFinite).sorted()
        let levels = range.compactMap(\.levelDB).filter(\.isFinite)
        var values = [String]()
        if pitches.count >= 3 {
            let mid = pitches.count / 2
            let median = (pitches[mid] + pitches[(pitches.count - 1) / 2]) / 2
            values.append(String(format: "%.0f Hz median", median))
        }
        if let level = levels.max() {
            values.append(String(format: "%.0f dBFS max", level))
        }
        return values.isEmpty ? nil : "Mix  ·  " + values.joined(separator: "  ·  ")
    }

}

/// Audio processing is independent of video inference and player seeks. A file is
/// decoded once, forward, using the media timestamps rather than wall clock time.
enum VoiceScan {
    static func run(_ url: URL, trackIndex: Int = 0, audit: AudioAudit? = nil, deliver: @escaping ([VoicePoint]) -> Void) async throws {
        let engine = VoiceEngine(source: .file(track: trackIndex))
        var batch: [VoicePoint] = []
        var sent = false
        try await AudioReader.read(url, trackIndex: trackIndex, audit: audit) { pcm, start in
            guard !Task.isCancelled else { return }
            batch.append(contentsOf: engine.push(pcm, at: start))
            if batch.count >= (sent ? 200 : 10) {
                deliver(batch)
                batch.removeAll(keepingCapacity: true)
                sent = true
            }
        }
        try Task.checkCancellation()
        if !batch.isEmpty { deliver(batch) }
    }
}

/// Exactly one producer per source. Only measurements cross into the UI, never PCM.
final class LiveVoiceInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [VoicePoint] = []
    private var engine: VoiceEngine?

    init(engine: VoiceEngine = VoiceEngine()) { self.engine = engine }

    func feed(_ samples: [Float], at start: Double) {
        guard let engine = lock.withLock({ self.engine }) else { return }
        let points = engine.push(samples, at: start)
        if points.isEmpty { return }
        lock.withLock {
            // A close during analysis must also discard that in-flight result.
            guard self.engine === engine else { return }
            pending.append(contentsOf: points)
            if pending.count > 120 { pending.removeFirst(pending.count - 120) }
        }
    }

    /// Detach the PCM accumulator and deliver completed measurements once.
    /// A callback already in progress may finish privately, never republish.
    @discardableResult
    func close() -> [VoicePoint] {
        lock.withLock {
            engine = nil
            defer { pending = [] }
            return pending
        }
    }

    func drain() -> [VoicePoint] {
        lock.withLock {
            defer { pending = [] }
            return pending
        }
    }
}

struct LivePerformance {
    private(set) var samples: [Double] = []
    private(set) var shown = 0
    var input = 0
    var dropped = 0

    mutating func observe(_ analysisMS: Double) {
        guard analysisMS.isFinite, analysisMS >= 0 else { return }
        shown += 1
        samples.append(analysisMS)
        if samples.count > 300 { samples.removeFirst() }
    }

    var summary: String {
        guard !samples.isEmpty else { return "Waiting for complete frames" }
        let times = samples.sorted()
        let p50 = times[(times.count - 1) / 2]
        let p95 = times[Int(ceil(Double(times.count) * 0.95)) - 1]
        return String(format: "Analysis p50 %.0f · p95 %.0f ms\n%d input · %d busy drops · %d shown", p50, p95, input, dropped, shown)
    }
}
