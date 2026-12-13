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
    var qualityWindows = 0
    var pointsCount = 0
    var pitchMedian: Double?
    var levelMedian: Double?

    private static func median(_ values: [Double], minimum: Int = 1) -> Double? {
        let sorted = values.filter(\.isFinite).sorted()
        guard sorted.count >= minimum else { return nil }
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    static func build(points raw: [VoicePoint], lines: [TranscriptLine], through: Double) -> Self {
        var report = Self()
        guard through >= 0, through.isFinite else { return report }
        let points = raw.filter { $0.time.isFinite && $0.time >= 0 && $0.time <= through }
            .sorted { $0.time < $1.time }
        report.turns = AcousticTurns.analyze(points)
        report.pointsCount = points.count
        report.qualityWindows = points.filter { $0.jitterPercent != nil && $0.shimmerPercent != nil }.count
        report.jitterPercent = median(points.compactMap(\.jitterPercent), minimum: 3)
        report.shimmerPercent = median(points.compactMap(\.shimmerPercent), minimum: 3)
        report.harmonicityDB = median(points.compactMap(\.harmonicityDB), minimum: 3)
        report.pitchMedian = median(points.compactMap(\.pitchHz), minimum: 3)
        report.levelMedian = median(points.compactMap(\.levelDB), minimum: 3)
        report.moments = shifts(points, label: "Mix")
        var quiet: Double?
        var previous = -1.0
        for p in points {
            if p.time - previous > 0.115 { quiet = nil }
            if let db = p.levelDB, db.isFinite && db < -45 {
                if quiet == nil { quiet = max(0, p.time - 0.1) }
            } else if let start = quiet {
                if previous - start >= 0.5 && p.levelDB != nil {
                    report.moments.append(.init(time: start, detail: String(format: "Low level  %.1f s below −45 dBFS", previous - start)))
                }
                quiet = nil
            }
            previous = p.time
        }
        let captions = lines.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start &&
            $0.end <= through && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted { $0.start < $1.start }
        var cues: [String: [TranscriptLine]] = [:]
        var delays: [String: [Double]] = [:]
        var active: (label: String, end: Double)?
        for line in captions {
            let label = line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty { cues[label, default: []].append(line) }
            if let last = active {
                let gap = line.start - last.end
                if !label.isEmpty && !last.label.isEmpty && label != last.label {
                    if gap < 0 {
                        let duration = min(line.end, last.end) - line.start
                        report.moments.append(.init(time: line.start, detail: String(format: "Caption overlap  %@ and %@  %.2f s", last.label, label, duration)))
                    } else {
                        delays[label, default: []].append(gap)
                        report.moments.append(.init(time: line.start, detail: String(format: "Caption handoff  %@ → %@  %.2f s", last.label, label, gap)))
                    }
                } else if gap >= 0.5 {
                    report.moments.append(.init(time: last.end, detail: String(format: "Caption gap  %.2f s", gap)))
                }
                if last.end > line.end { continue }
            }
            active = (label, line.end)
        }
        // A 100 ms window must lie wholly within a single labelled cue and
        // intersect no other cue, even if the other speaker is unknown.
        var exclusive: [String: [VoicePoint]] = [:]
        var next = 0
        var current: [Int] = []
        for p in points {
            if Task.isCancelled { return Self() }
            let start = p.time - 0.1
            while next < captions.count, captions[next].start < p.time - 1e-7 {
                current.append(next); next += 1
            }
            current.removeAll { captions[$0].end <= start + 1e-7 }
            guard current.count == 1, let index = current.first else { continue }
            let line = captions[index]
            let label = line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty && line.start <= start + 1e-7 && p.time <= line.end + 1e-7 {
                exclusive[label, default: []].append(p)
            }
        }
        for (label, group) in cues {
            var stats = describe(group, label: label)
            stats.responseDelay = median(delays[label] ?? [])
            let samples = exclusive[label] ?? []
            let pitch = samples.compactMap(\.pitchHz).filter(\.isFinite)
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
        var result: [VoiceMoment] = []
        for p in points {
            guard let hz = p.pitchHz, hz.isFinite, hz > 0, let level = p.levelDB, level.isFinite else { continue }
            if let prev = history.last, p.time - prev.time > 15 { history.removeAll(keepingCapacity: true) }
            history.append(p)
            if history.count > 33 { history.removeFirst() }
            guard p.time >= nextMarker, history.count >= 13 else { continue }
            let tail = history.suffix(3)
            guard let first = tail.first, p.time - first.time <= 0.22 else { continue }
            let base = history.dropLast(3)
            guard let baseline = median(base.compactMap(\.pitchHz)),
                  let intensity = median(base.compactMap(\.levelDB)),
                  let current = median(tail.compactMap(\.pitchHz)),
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
