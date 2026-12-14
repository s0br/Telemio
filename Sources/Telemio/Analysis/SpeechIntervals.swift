import Foundation

/// Temporary integer labels are local to an annotation. Time is measured
/// exactly between interval boundaries, including concurrent speaker-seconds.
struct SpeechInterval: Decodable, Sendable {
    let start, end: Double
    let speaker: Int
}

enum SpeechIntervals {
    enum Failure: Error { case invalid }
    struct Score: Encodable {
        var referenceSeconds = 0.0
        var hypothesisSeconds = 0.0
        var overlapSeconds = 0.0
        var unassignedSeconds = 0.0
        var missSeconds = 0.0
        var falseAlarmSeconds = 0.0
        var confusionSeconds = 0.0
        var errorRate: Double?
    }

    private struct Edge {
        let time: Double
        let label: Int
        let hypothesis, starts: Bool
    }

    /// Anonymous groups have no ground-truth names. Find a single one-to-one
    /// permutation for the whole recording, never a new mapping per interval.
    /// AcousticTurns produces at most eight groups (three binary splits).
    private static func bestMatch(_ weights: [Int: [Int: Double]], labels: [Int]) -> Double {
        var best: [Int: Double] = [0: 0]
        for key in weights.keys.sorted() {
            guard let row = weights[key] else { continue }
            var next = best
            for (mask, value) in best {
                for (j, label) in labels.enumerated() where mask & (1 << j) == 0 {
                    guard let weight = row[label] else { continue }
                    let target = mask | (1 << j)
                    next[target] = max(next[target] ?? 0, value + weight)
                }
            }
            best = next
        }
        return best.values.max() ?? 0
    }

    static func score(reference: [SpeechInterval], hypothesis: [SpeechInterval],
                      duration: Double, anonymous: Bool) throws -> Score {
        guard duration > 0, duration.isFinite, reference.count <= 40_000, hypothesis.count <= 100_000 else {
            throw Failure.invalid
        }
        var edges: [Edge] = []
        for (isHypothesis, rows) in [(false, reference), (true, hypothesis)] {
            for row in rows {
                guard row.start >= 0, row.end <= duration, row.start < row.end,
                      row.speaker > 0 || (isHypothesis && anonymous && row.speaker == 0) else {
                    throw Failure.invalid
                }
                edges.append(Edge(time: row.start, label: row.speaker, hypothesis: isHypothesis, starts: true))
                edges.append(Edge(time: row.end, label: row.speaker, hypothesis: isHypothesis, starts: false))
            }
        }
        let groups = Set(hypothesis.map(\.speaker)).subtracting([0]).sorted()
        if anonymous && (groups.count > 8 || Set(reference.map(\.speaker)).count > 512) { throw Failure.invalid }
        edges.sort { $0.time == $1.time ? !$0.starts && $1.starts : $0.time < $1.time }
        var ref = Set<Int>(), hyp = Set<Int>()
        var weights: [Int: [Int: Double]] = [:]
        var result = Score()
        var previous = 0.0
        var correct = 0.0
        for edge in edges {
            let span = edge.time - previous
            previous = edge.time
            if span > 0 {
                result.referenceSeconds += Double(ref.count) * span
                result.hypothesisSeconds += Double(hyp.count) * span
                if ref.count >= 2 { result.overlapSeconds += span }
                if hyp.contains(0) { result.unassignedSeconds += span }
                result.missSeconds += Double(max(0, ref.count - hyp.count)) * span
                result.falseAlarmSeconds += Double(max(0, hyp.count - ref.count)) * span
                result.confusionSeconds += Double(min(ref.count, hyp.count)) * span
                if anonymous {
                    for id in ref {
                        for group in hyp where group > 0 { weights[id, default: [:]][group, default: 0] += span }
                    }
                } else { correct += Double(ref.intersection(hyp).count) * span }
            }
            if edge.hypothesis {
                if edge.starts {
                    guard hyp.insert(edge.label).inserted, hyp.count <= 32 else { throw Failure.invalid }
                } else { hyp.remove(edge.label) }
            } else if edge.starts {
                guard ref.insert(edge.label).inserted, ref.count <= 32 else { throw Failure.invalid }
            } else { ref.remove(edge.label) }
        }
        if anonymous { correct = bestMatch(weights, labels: groups) }
        result.confusionSeconds = max(0, result.confusionSeconds - correct)
        if result.referenceSeconds > 0 {
            result.errorRate = (result.missSeconds + result.falseAlarmSeconds + result.confusionSeconds)
                / result.referenceSeconds
        }
        return result
    }
}
