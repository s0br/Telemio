import Foundation

struct SpeakerStats: Sendable {
    var label: String
    var seconds = 0.0
    var words = 0
    var fillers = 0
    var repetitions = 0
    var restarts = 0
    var wordsPerMinute: Double?
    var rateChangeWPM: Double?
    var responseDelay: Double?
    var pitchHz: Double?
    var pitchSD: Double?
    var levelDB: Double?
    var changes: [VoiceMoment] = []
    var exclusiveWindows = 0
    var hasCaptionOverlap = false
}

struct VoiceMoment: Sendable {
    let time: Double
    let detail: String
}

struct AcousticReport: Sendable {
    var speakers: [SpeakerStats] = []
    var turns: [AcousticTurn] = []
    var moments: [VoiceMoment] = []
    var jitterPercent: Double?
    var shimmerPercent: Double?
    var harmonicityDB: Double?
    var source: VoicePoint.Source = .unspecified
    var conflictingSources = false
    var qualityWindows = 0
    var pitchWindows = 0
    var jitterWindows = 0
    var shimmerWindows = 0
    var harmonicityWindows = 0
    var rejectedWindows = 0
    var captionOverlaps: [Range<Double>] = []
    var qualitySummary: String {
        if conflictingSources { return "Multiple inputs. Choose a single stream." }
        return "\(pointsCount) windows · pitch \(pitchWindows) · jitter \(jitterWindows) · shimmer \(shimmerWindows)"
            + " · harmonicity \(harmonicityWindows) · overlap \(overlappingWindows) · rejected \(rejectedWindows)"
    }
    var pointsCount = 0
    var overlappingWindows = 0
    var pauses: [Range<Double>] = []
    var pitchMedian: Double?
    var levelMedian: Double?

    private static func median(_ values: [Double], minimum: Int = 1) -> Double? {
        let sorted = values.filter(\.isFinite).sorted()
        guard sorted.count >= minimum else { return nil }
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    /// Union of actual caption intersections, even with three or more nested
    /// cues. A handoff inside one analysis window is not an overlap. Input
    /// is sorted by start, and no intervals extend beyond the playhead.
    private static func overlaps(_ sorted: [TranscriptLine], through: Double) -> [Range<Double>] {
        var result: [Range<Double>] = []
        var horizon = 0.0
        for cue in sorted {
            let stop = min(through, cue.end)
            let end = min(horizon, stop)
            if cue.start < end {
                if let last = result.last, cue.start <= last.upperBound {
                    result[result.count - 1] = last.lowerBound..<max(last.upperBound, end)
                } else {
                    result.append(cue.start..<end)
                }
            }
            horizon = max(horizon, stop)
        }
        return result
    }

    static func build(points raw: [VoicePoint], lines: [TranscriptLine], through: Double) -> Self {
        var report = Self()
        guard through >= 0, through.isFinite else { return report }
        let points = raw.filter { $0.time.isFinite && $0.time >= 0 && $0.time <= through }
            .sorted { $0.time < $1.time }
        if let source = points.first?.source {
            guard points.allSatisfy({ $0.source == source }) else {
                report.conflictingSources = true
                return report
            }
            report.source = source
        }
        report.pointsCount = points.count
        let trusted = points.filter { $0.flags.isEmpty && $0.levelDB?.isFinite == true }
        report.rejectedWindows = points.filter { !$0.flags.intersection([.clipped, .invalid]).isEmpty }.count
        let pitched = trusted.filter { $0.usablePitch != nil }
        let jitter = pitched.compactMap(\.jitterPercent).filter { $0.isFinite && $0 >= 0 }
        let shimmer = pitched.compactMap(\.shimmerPercent).filter { $0.isFinite && $0 >= 0 }
        let harmonicity = pitched.compactMap(\.harmonicityDB).filter(\.isFinite)
        report.pitchWindows = pitched.count
        report.jitterWindows = jitter.count
        report.shimmerWindows = shimmer.count
        report.harmonicityWindows = harmonicity.count
        report.qualityWindows = pitched.filter { p in
            guard let j = p.jitterPercent, let s = p.shimmerPercent else { return false }
            return j.isFinite && s.isFinite && j >= 0 && s >= 0
        }.count
        report.jitterPercent = median(jitter, minimum: 3)
        report.shimmerPercent = median(shimmer, minimum: 3)
        report.harmonicityDB = median(harmonicity, minimum: 3)
        report.pitchMedian = median(pitched.compactMap(\.usablePitch), minimum: 3)
        report.levelMedian = median(trusted.compactMap(\.levelDB), minimum: 3)
        report.moments = shifts(points, label: "Mix")
        var quiet: Double?
        var previousPoint: VoicePoint?
        for p in points {
            if let before = previousPoint, !p.follows(before) {
                quiet = nil
                previousPoint = nil
            }
            if p.quiet(below: -45) == true {
                if quiet == nil {
                    if let before = previousPoint, before.quiet(below: -45) == false {
                        quiet = before.refinedQuietStart
                    } else {
                        quiet = max(0, p.time - 0.1)
                    }
                }
            } else if let start = quiet {
                if p.quiet(below: -45) == false {
                    let end = p.refinedQuietEnd
                    if end - start >= 0.5 - 1e-7 {
                        report.pauses.append(start..<end)
                        report.moments.append(.init(time: start, detail: String(format: "Low level  %.1f s below −45 dBFS", end - start)))
                    }
                }
                quiet = nil
            }
            previousPoint = p
        }
        // A cue still in progress can rule out an exclusive measurement.
        // Only completed cues contribute text, labels or delivery statistics.
        let captions = lines.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start &&
            $0.start < through && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted { $0.start < $1.start }
        report.captionOverlaps = overlaps(captions, through: through)
        report.turns = AcousticTurns.analyze(points, excluding: report.captionOverlaps)
        let unfinishedStart = captions.first { $0.end > through }?.start ?? .infinity
        var cues: [String: [TranscriptLine]] = [:]
        var delays: [String: [Double]] = [:]
        var overlappingLabels = Set<String>()
        var active: (label: String, end: Double)?
        for line in captions where line.end <= through {
            let label = line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { cues[label, default: []].append(line) }
            if line.end > unfinishedStart { overlappingLabels.insert(label) }
            if let last = active {
                let gap = line.start - last.end
                if gap < 0 {
                    overlappingLabels.insert(label)
                    overlappingLabels.insert(last.label)
                }
                if !label.isEmpty && !last.label.isEmpty && label != last.label {
                    if gap < 0 {
                        let duration = min(line.end, last.end) - line.start
                        report.moments.append(.init(time: line.start, detail: String(format: "Caption overlap  %@ and %@  %.2f s", last.label, label, duration)))
                    } else if line.start <= unfinishedStart {
                        delays[label, default: []].append(gap)
                        report.moments.append(.init(time: line.start, detail: String(format: "Caption handoff  %@ → %@  %.2f s", last.label, label, gap)))
                    }
                } else if gap >= 0.5 && line.start <= unfinishedStart {
                    report.moments.append(.init(time: last.end, detail: String(format: "Caption gap  %.2f s", gap)))
                }
                if last.end > line.end { continue }
            }
            active = (label, line.end)
        }
        // A 100 ms window must lie wholly within a single labelled cue and
        // intersect no other cue, even if the other speaker is unknown.
        var exclusive: [String: [VoicePoint]] = [:]
        // The two furthest-reaching ends among already-opened cues suffice
        // to decide exclusivity, even in a heavily nested transcript.
        var next = 0, overlap = 0
        var leading: Int?
        var secondEnd = -Double.infinity
        for p in points {
            if Task.isCancelled { return Self() }
            let start = p.time - 0.1
            while next < captions.count, captions[next].start < p.time - 1e-7 {
                if let old = leading {
                    if captions[next].end >= captions[old].end {
                        secondEnd = captions[old].end
                        leading = next
                    } else {
                        secondEnd = max(secondEnd, captions[next].end)
                    }
                } else { leading = next }
                next += 1
            }
            while overlap < report.captionOverlaps.count, report.captionOverlaps[overlap].upperBound <= start + 1e-7 {
                overlap += 1
            }
            if overlap < report.captionOverlaps.count, report.captionOverlaps[overlap].lowerBound < p.time - 1e-7 {
                report.overlappingWindows += 1
            }
            guard let index = leading, secondEnd <= start + 1e-7,
                  p.flags.intersection([.clipped, .invalid]).isEmpty else { continue }
            let line = captions[index]
            guard line.end <= through else { continue }
            let label = line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty && line.start <= start + 1e-7 && p.time <= line.end + 1e-7 {
                exclusive[label, default: []].append(p)
            }
        }
        for (label, group) in cues {
            var stats = describe(group, label: label)
            stats.responseDelay = median(delays[label] ?? [])
            let samples = exclusive[label] ?? []
            stats.exclusiveWindows = samples.count
            stats.hasCaptionOverlap = overlappingLabels.contains(label)
            let pitch = samples.compactMap(\.usablePitch).filter(\.isFinite)
            stats.pitchHz = median(pitch, minimum: 5)
            stats.levelDB = median(samples.compactMap(\.levelDB), minimum: 5)
            if pitch.count >= 5 {
                let mean = pitch.reduce(0, +) / Double(pitch.count)
                let variance = pitch.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(pitch.count)
                stats.pitchSD = variance.squareRoot()
            }
            stats.changes = shifts(samples, label: label)
            report.moments.append(contentsOf: stats.changes)
            report.speakers.append(stats)
        }
        report.speakers.sort { $0.seconds == $1.seconds ? $0.label < $1.label : $0.seconds > $1.seconds }
        report.moments.sort { $0.time < $1.time }
        return report
    }

    /// Compare 300 ms against up to 30 preceding pitched windows for this same
    /// source. A dropout or a long pause invalidates the comparison.
    private static func shifts(_ points: [VoicePoint], label: String) -> [VoiceMoment] {
        var history: [VoicePoint] = []
        var nextMarker = 0.0
        var previous: VoicePoint?
        var result: [VoiceMoment] = []
        for p in points {
            // Check continuity before skipping unpitched windows. Observed
            // silence and lost input have different effects on the baseline.
            if !p.flags.intersection([.invalid, .clipped]).isEmpty || previous.map({ !p.follows($0) }) == true {
                history.removeAll(keepingCapacity: true)
                nextMarker = 0
            }
            previous = p
            guard let hz = p.usablePitch, hz.isFinite, hz > 0, let level = p.levelDB, level.isFinite else { continue }
            if let prev = history.last, p.time - prev.time > 15 { history.removeAll(keepingCapacity: true) }
            history.append(p)
            if history.count > 33 { history.removeFirst() }
            guard p.time >= nextMarker, history.count >= 13 else { continue }
            let tail = history.suffix(3)
            guard let first = tail.first, p.time - first.time <= 0.22 else { continue }
            let base = history.dropLast(3)
            guard let baseline = median(base.compactMap(\.usablePitch)),
                  let intensity = median(base.compactMap(\.levelDB)),
                  let current = median(tail.compactMap(\.usablePitch)),
                  let levelNow = median(tail.compactMap(\.levelDB)) else { continue }
            let shift = (current / baseline - 1) * 100
            let delta = levelNow - intensity
            guard abs(shift) >= 20 || abs(delta) >= 6 else { continue }
            let text = String(format: "%@  pitch %+.0f%%  level %+.1f dB", label, shift, delta)
            result.append(.init(time: first.time - 0.1, detail: text))
            nextMarker = p.time + 1.5
        }
        return result
    }

    private static func describe(_ lines: [TranscriptLine], label: String) -> SpeakerStats {
        var stats = SpeakerStats(label: label)
        var end = 0.0
        var rates: [(words: Int, span: Double)] = []
        let fillers: Set<String> = ["um", "uh", "erm", "hmm", "umm", "uhh"]
        for line in lines {
            let words = line.text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
            stats.words += words.count
            stats.fillers += words.filter { fillers.contains($0) }.count
            for (a, b) in zip(words, words.dropFirst()) {
                if a == b { stats.repetitions += 1 }
                if a == "i" && b == "mean" || a == "sorry" && b == "i" { stats.restarts += 1 }
            }
            let span = max(0, line.end - max(end, line.start))
            if span > 0 { rates.append((words.count, span)) }
            stats.seconds += span
            end = max(end, line.end)
        }
        if stats.seconds >= 2 && stats.words >= 3 {
            stats.wordsPerMinute = Double(stats.words) * 60 / stats.seconds
        }
        func speed(_ values: ArraySlice<(words: Int, span: Double)>) -> Double? {
            let length = values.reduce(0.0) { $0 + $1.span }
            let count = values.reduce(0) { $0 + $1.words }
            return length >= 3 && count >= 4 ? Double(count) * 60 / length : nil
        }
        let half = rates.count / 2
        if let before = speed(rates.prefix(half)), let after = speed(rates.suffix(half)) {
            stats.rateChangeWPM = after - before
        }
        return stats
    }
}
