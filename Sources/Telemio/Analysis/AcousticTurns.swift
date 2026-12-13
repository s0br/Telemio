import Foundation

struct AcousticTurn: Sendable, Equatable {
    var start: Double
    var end: Double
    var cluster: Int?
    // Separation from the next nearest group, not a probability of identity.
    var confidence: Double?
}

/// Experimental within-recording diarization. Spectral clustering of a bounded
/// landmark graph keeps cost independent of meeting length after feature extraction.
/// Unvoiced, clipped and ambiguous segments are not assigned to a speaker.
enum AcousticTurns {
    private struct Segment {
        var start: Double
        var end: Double
        var vector: [Double]
    }

    static func analyze(_ points: [VoicePoint]) -> [AcousticTurn] {
        var segments: [Segment] = []
        var batch: [VoicePoint] = []
        var last = -Double.infinity
        func finish() {
            defer { batch.removeAll(keepingCapacity: true) }
            guard let first = batch.first, let end = batch.last, batch.count >= 3 else { return }
            var vector: [Double] = []
            if batch.count >= 5 {
                for band in 0..<12 {
                    vector.append(median(batch.compactMap { $0.spectrum.map { Double($0[band]) } }))
                }
                vector.append(median(batch.compactMap { $0.pitchHz.map { 12 * log2($0 / 150) } }))
            }
            segments.append(.init(start: max(0, first.time - 0.1), end: end.time, vector: vector))
        }
        for point in points {
            guard !Task.isCancelled else { return [] }
            if point.time - last > 0.115 { finish() }
            last = point.time
            guard let hz = point.pitchHz, (65...400).contains(hz), let bands = point.spectrum,
                  bands.count == 12, bands.allSatisfy({ $0.isFinite }) else { continue }
            if let prev = batch.last, point.time - prev.time > 0.46 || batch.count >= 15 { finish() }
            batch.append(point)
        }
        finish()
        let usable = segments.filter { !$0.vector.isEmpty }
        let n = min(72, usable.count)
        let landmarks = (0..<n).map { usable[$0 * usable.count / n].vector }
        let centers = n >= 3 ? split(landmarks, depth: 0).map(center) : []
        var turns: [AcousticTurn] = []
        var indexes: [Int: Int] = [:]
        for segment in segments {
            var turn = AcousticTurn(start: segment.start, end: segment.end)
            if !segment.vector.isEmpty {
                let distances = centers.enumerated().map { (index: $0.offset, d: distance(segment.vector, $0.element)) }
                    .sorted { $0.d < $1.d }
                if let best = distances.first, best.d < 1.14 {
                    let margin = distances.count > 1 ? 1 - best.d / max(0.001, distances[1].d) : 1
                    if margin > 0.26 {
                        if indexes[best.index] == nil { indexes[best.index] = indexes.count + 1 }
                        turn.cluster = indexes[best.index]
                        turn.confidence = min(1 - best.d / 1.55, margin)
                    }
                }
            }
            if let previous = turns.last, previous.cluster == turn.cluster,
               turn.start - previous.end < 0.12 {
                turns[turns.count - 1].end = turn.end
                if let a = previous.confidence, let b = turn.confidence {
                    turns[turns.count - 1].confidence = min(a, b)
                }
            } else { turns.append(turn) }
        }
        return turns
    }

    private static func median(_ values: [Double]) -> Double {
        let v = values.sorted()
        return (v[(v.count - 1) / 2] + v[v.count / 2]) / 2
    }

    private static func center(_ vectors: [[Double]]) -> [Double] {
        (0..<13).map { i in median(vectors.map { $0[i] }) }
    }

    private static func distance(_ a: [Double], _ b: [Double]) -> Double {
        var square = 0.0
        for i in 0..<12 {
            let delta = (a[i] - b[i]) / 9
            square += delta * delta
        }
        let pitch = (a[12] - b[12]) / 11
        return sqrt(square / 12 + pitch * pitch)
    }

    /// Second eigenvector of the random-walk matrix, orthogonal to the constant
    /// eigenvector under the degree-weighted inner product. Require both a
    /// graph cut and a timbre difference, so a pitch jump alone cannot split a voice.
    private static func split(_ x: [[Double]], depth: Int) -> [[[Double]]] {
        let n = x.count
        guard n >= 6, depth < 3, !Task.isCancelled else { return [x] }
        var graph = Array(repeating: 0.0, count: n * n)
        var degree = Array(repeating: 0.0, count: n)
        var seed = 0
        var farthest = 0.0
        for i in 0..<n {
            for j in 0..<i {
                let d = distance(x[i], x[j])
                if d > farthest { farthest = d; seed = i }
                let affinity = max(0.00001, exp(-d * d / 0.72))
                graph[i * n + j] = affinity
                graph[j * n + i] = affinity
                degree[i] += affinity
                degree[j] += affinity
            }
        }
        guard farthest > 1.05 else { return [x] }
        let total = degree.reduce(0, +)
        var v = x.map { distance(x[seed], $0) }
        var eigenvalue = 0.0
        var next = v
        for _ in 0..<36 {
            guard !Task.isCancelled else { return [x] }
            let mean = (0..<n).reduce(0.0) { $0 + degree[$1] * v[$1] } / total
            var scale = 0.0
            for i in 0..<n { v[i] -= mean; scale += degree[i] * v[i] * v[i] }
            guard scale > 1e-12 else { return [x] }
            let norm = sqrt(scale)
            for i in 0..<n { v[i] /= norm }
            eigenvalue = 0
            for i in 0..<n {
                var sum = 0.0
                for j in 0..<n { sum += graph[i * n + j] * v[j] }
                next[i] = sum / degree[i]
                eigenvalue += v[i] * sum
            }
            swap(&v, &next)
        }
        guard eigenvalue > 0.62 else { return [x] }
        let left = x.indices.filter { v[$0] < 0 }.map { x[$0] }
        let right = x.indices.filter { v[$0] >= 0 }.map { x[$0] }
        guard left.count >= 3, right.count >= 3 else { return [x] }
        var a = center(left), b = center(right)
        a[12] = 0; b[12] = 0
        guard distance(a, b) > 0.62 else { return [x] }
        return split(left, depth: depth + 1) + split(right, depth: depth + 1)
    }

    /// Return a proposal for review. Only unlabelled captions dominated by one
    /// confident group are eligible. Never relabel existing or overlapping speech.
    static func propose(lines: [TranscriptLine], turns: [AcousticTurn], names: [Int: String]) -> [TranscriptLine] {
        var out = lines
        let ordered = lines.indices.filter { lines[$0].start.isFinite && lines[$0].end.isFinite }
            .sorted { lines[$0].start < lines[$1].start }
        var lastEnd = -Double.infinity
        var cursor = 0
        for (i, index) in ordered.enumerated() {
            let line = lines[index]
            defer { lastEnd = max(lastEnd, line.end) }
            guard line.speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  line.start >= lastEnd, line.start >= 0, line.end > line.start,
                  i + 1 == ordered.count || lines[ordered[i + 1]].start >= line.end else { continue }
            while cursor < turns.count && turns[cursor].end <= line.start { cursor += 1 }
            var group: Int?
            var coverage = 0.0
            for t in turns[cursor...] {
                if t.start >= line.end { break }
                guard let k = t.cluster, (t.confidence ?? 0) >= 0.43,
                      group == nil || group == k else { group = nil; break }
                coverage += max(0, min(line.end, t.end) - max(line.start, t.start))
                group = k
            }
            guard coverage >= 0.65 * (line.end - line.start), let group,
                  let name = names[group]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name.count <= 80 else { continue }
            out[index] = .init(start: line.start, end: line.end, speaker: name, text: line.text)
        }
        return out
    }
}
