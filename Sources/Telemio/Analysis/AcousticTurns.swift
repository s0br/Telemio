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
        let continuity: Int
        let runID: Int
    }

    /// Exclusions are source-time ranges in ascending order, merged by
    /// AcousticReport. Never train a voice group on a known caption overlap.
    static func analyze(_ points: [VoicePoint], excluding overlaps: [Range<Double>] = []) -> [AcousticTurn] {
        guard let input = points.first?.source, points.allSatisfy({ $0.source == input }) else { return [] }
        var runs: [(points: [VoicePoint], continuity: Int)] = []
        var current: [VoicePoint] = []
        var previous: VoicePoint?
        var overlap = 0
        var continuity = 0
        func flushRun() {
            defer { current.removeAll(keepingCapacity: true) }
            guard current.count >= 3 else { return }
            runs.append((current, continuity))
        }
        for point in points {
            guard !Task.isCancelled else { return [] }
            // A short unvoiced consonant may be part of a turn. A missing or
            // corrupt packet prevents same-group merges, and observed silence
            // separates distinct turns instead of bridging speaker handoffs.
            guard point.time.isFinite, point.time >= 0,
                  previous.map({ point.time > $0.time }) ?? true else { return [] }
            while overlap < overlaps.count, overlaps[overlap].upperBound <= point.time - 0.1 + 1e-7 {
                overlap += 1
            }
            let masked = overlap < overlaps.count && overlaps[overlap].lowerBound < point.time - 1e-7
            let interrupted = previous.map { !point.follows($0) } ?? false
            previous = point
            if interrupted || masked || !point.flags.intersection([.invalid, .clipped]).isEmpty {
                flushRun()
                continuity += 1
            }
            guard !masked else { continue }
            if point.usablePitch != nil, let bands = point.spectrum,
               bands.count == 12, bands.allSatisfy({ $0.isFinite }) {
                if let prev = current.last, point.time - prev.time > 0.46 { flushRun() }
                current.append(point)
            } else if point.quiet(below: -45) == true {
                flushRun()
            }
        }
        flushRun()

        // Split continuous runs at strong acoustic change points (requiring both
        // overall and timbre divergence so pitch shifts never split one voice),
        // then partition into balanced 5-8 frame chunks to avoid orphan tails.
        var segments: [Segment] = []
        var runID = 0
        for (run, runContinuity) in runs {
            guard !Task.isCancelled else { return [] }
            let vectors = run.map(frameVector)
            let count = run.count
            var changeScores: [Int: Double] = [:]
            if count >= 10 {
                for k in 3..<(count - 2) {
                    let leftCenter = center(Array(vectors[max(0, k - 5)..<k]))
                    let rightCenter = center(Array(vectors[k..<min(count, k + 5)]))
                    let overall = distance(leftCenter, rightCenter)
                    if overall > 0.85 && timbreDistance(leftCenter, rightCenter) > 0.60 {
                        changeScores[k] = overall
                    }
                }
            }
            var boundaries = [0]
            var lastBoundary = 0
            for k in changeScores.keys.sorted() {
                guard k - lastBoundary >= 5, count - k >= 5, let score = changeScores[k] else { continue }
                let isLocalPeak = ((k - 3)...(k + 3)).allSatisfy { score >= (changeScores[$0] ?? 0) }
                if isLocalPeak {
                    boundaries.append(k)
                    lastBoundary = k
                }
            }
            boundaries.append(count)

            for idx in 0..<(boundaries.count - 1) {
                let slice = Array(run[boundaries[idx]..<boundaries[idx + 1]])
                guard slice.count >= 3 else { continue }
                runID += 1
                if slice.count < 10 {
                    let vector = slice.count >= 5 ? summarize(slice) : []
                    segments.append(.init(start: slice[0].refinedQuietEnd, end: slice[slice.count - 1].refinedQuietStart,
                                          vector: vector, continuity: runContinuity, runID: runID))
                } else {
                    var chunks = max(2, Int(ceil(Double(slice.count) / 8.0)))
                    while slice.count / chunks < 5 && chunks > 1 { chunks -= 1 }
                    for chunkIndex in 0..<chunks {
                        let lo = chunkIndex * slice.count / chunks
                        let hi = (chunkIndex + 1) * slice.count / chunks
                        let chunk = Array(slice[lo..<hi])
                        let vector = chunk.count >= 5 ? summarize(chunk) : []
                        segments.append(.init(start: chunk[0].refinedQuietEnd, end: chunk[chunk.count - 1].refinedQuietStart,
                                              vector: vector, continuity: runContinuity, runID: runID))
                    }
                }
            }
        }

        let usable = segments.filter { !$0.vector.isEmpty }
        let n = min(96, usable.count)
        let landmarks = (0..<n).map { usable[$0 * usable.count / n].vector }
        var centers = n >= 3 ? split(landmarks, depth: 0).map(center) : []

        // Refine centers over all usable segments via bounded k-medians, then
        // merge any centers that no longer have genuine vocal-tract timbre separation.
        if centers.count >= 2 {
            for _ in 0..<3 {
                guard !Task.isCancelled else { return [] }
                var buckets = Array(repeating: [[Double]](), count: centers.count)
                for segment in usable {
                    var bestIndex = 0
                    var bestDistance = Double.infinity
                    for (index, c) in centers.enumerated() {
                        let d = distance(segment.vector, c)
                        if d < bestDistance { bestDistance = d; bestIndex = index }
                    }
                    if bestDistance < 1.25 { buckets[bestIndex].append(segment.vector) }
                }
                var updated: [[Double]] = []
                for (index, members) in buckets.enumerated() {
                    if members.count >= 2 { updated.append(center(members)) }
                    else if !members.isEmpty { updated.append(centers[index]) }
                }
                if updated.isEmpty { break }
                centers = updated
            }
            var merged = true
            while merged && centers.count > 1 {
                merged = false
                outer: for i in 0..<centers.count {
                    for j in (i + 1)..<centers.count {
                        if timbreDistance(centers[i], centers[j]) <= 0.50 {
                            centers[i] = (0..<13).map { 0.5 * (centers[i][$0] + centers[j][$0]) }
                            centers.remove(at: j)
                            merged = true
                            break outer
                        }
                    }
                }
            }
        }

        var assignments = Array<(cluster: Int?, confidence: Double?)>(repeating: (nil, nil), count: segments.count)
        for (idx, segment) in segments.enumerated() where !segment.vector.isEmpty && !centers.isEmpty {
            let distances = centers.enumerated().map { (index: $0.offset, d: distance(segment.vector, $0.element)) }
                .sorted { $0.d < $1.d }
            if let best = distances.first, best.d < 1.14 {
                let margin = distances.count > 1 ? 1 - best.d / max(0.001, distances[1].d) : 1
                if margin > 0.26 {
                    assignments[idx] = (best.index, min(1 - best.d / 1.55, margin))
                }
            }
        }
        // Rescue borderline vowel segments inside an acoustically homogeneous run
        // only when every confident segment in that same run agrees on the cluster.
        // Snapshot first-pass support once. Rescued chunks must never become
        // evidence for further rescues. This also avoids rescanning a full
        // long recording for each low-margin segment.
        var support: [Int: Set<Int>] = [:]
        for i in segments.indices {
            if let group = assignments[i].cluster {
                support[segments[i].runID, default: []].insert(group)
            }
        }
        for idx in segments.indices where assignments[idx].cluster == nil && !segments[idx].vector.isEmpty && !centers.isEmpty {
            guard !Task.isCancelled else { return [] }
            let distances = centers.enumerated().map { (index: $0.offset, d: distance(segments[idx].vector, $0.element)) }
                .sorted { $0.d < $1.d }
            guard let best = distances.first, best.d < 1.14 else { continue }
            let margin = distances.count > 1 ? 1 - best.d / max(0.001, distances[1].d) : 1
            guard margin > 0.14 else { continue }
            let run = segments[idx].runID
            if let groups = support[run], groups.count == 1, groups.contains(best.index) {
                assignments[idx] = (best.index, min(1 - best.d / 1.55, margin))
            }
        }

        var turns: [AcousticTurn] = []
        var indexes: [Int: Int] = [:]
        var lastContinuity: Int?
        var lastRunID: Int?
        for (idx, segment) in segments.enumerated() {
            var turn = AcousticTurn(start: segment.start, end: segment.end)
            if let rawCluster = assignments[idx].cluster {
                if indexes[rawCluster] == nil { indexes[rawCluster] = indexes.count + 1 }
                turn.cluster = indexes[rawCluster]
                turn.confidence = assignments[idx].confidence
            }
            if lastContinuity == segment.continuity, lastRunID == segment.runID,
               let previous = turns.last, previous.cluster == turn.cluster,
               turn.start - previous.end < 0.12 {
                turns[turns.count - 1].end = turn.end
                if let a = previous.confidence, let b = turn.confidence {
                    turns[turns.count - 1].confidence = min(a, b)
                }
            } else { turns.append(turn) }
            lastContinuity = segment.continuity
            lastRunID = segment.runID
        }
        return turns
    }

    private static func frameVector(_ point: VoicePoint) -> [Double] {
        var vector: [Double] = []
        vector.reserveCapacity(13)
        if let bands = point.spectrum {
            for band in 0..<12 { vector.append(Double(bands[band])) }
        }
        vector.append(12 * log2((point.pitchHz ?? 150) / 150))
        return vector
    }

    private static func summarize(_ batch: [VoicePoint]) -> [Double] {
        var vector: [Double] = []
        vector.reserveCapacity(13)
        for band in 0..<12 {
            vector.append(median(batch.compactMap { $0.spectrum.map { Double($0[band]) } }))
        }
        vector.append(median(batch.compactMap { $0.pitchHz.map { 12 * log2($0 / 150) } }))
        return vector
    }

    private static func median(_ values: [Double]) -> Double {
        let v = values.sorted()
        return (v[(v.count - 1) / 2] + v[v.count / 2]) / 2
    }

    private static func center(_ vectors: [[Double]]) -> [Double] {
        (0..<13).map { i in median(vectors.map { $0[i] }) }
    }

    private static func timbreDistance(_ a: [Double], _ b: [Double]) -> Double {
        var square = 0.0
        for i in 0..<12 {
            let delta = (a[i] - b[i]) / 9
            square += delta * delta
        }
        return sqrt(square / 12)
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
    /// eigenvector under the degree-weighted inner product. Sweep sorted values
    /// for minimum Normalized Cut to handle imbalanced and 3+ speaker calls,
    /// requiring both a clean graph cut and a timbre difference so a pitch jump
    /// alone cannot split a voice.
    private static func split(_ x: [[Double]], depth: Int) -> [[[Double]]] {
        let n = x.count
        guard n >= 6, depth < 3, !Task.isCancelled else { return [x] }
        var distances = Array(repeating: 0.0, count: n * n)
        var graph = Array(repeating: 0.0, count: n * n)
        var degree = Array(repeating: 0.0, count: n)
        var seed = 0
        var farthest = 0.0
        for i in 0..<n {
            for j in 0..<i {
                let d = distance(x[i], x[j])
                distances[i * n + j] = d
                distances[j * n + i] = d
                if d > farthest { farthest = d; seed = i }
                let affinity = max(0.00001, exp(-d * d / 0.25))
                graph[i * n + j] = affinity
                graph[j * n + i] = affinity
                degree[i] += affinity
                degree[j] += affinity
            }
        }
        guard farthest > 0.68 else { return [x] }
        let total = degree.reduce(0, +)
        var v = (0..<n).map { distances[seed * n + $0] }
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
        guard eigenvalue > 0.56 else { return [x] }
        let order = (0..<n).sorted { v[$0] < v[$1] }
        var bestCut = Double.infinity
        var bestSplit: Int?
        for k in 3...(n - 3) {
            var volL = 0.0, volR = 0.0
            for idx in 0..<k { volL += degree[order[idx]] }
            for idx in k..<n { volR += degree[order[idx]] }
            guard volL > 0, volR > 0 else { continue }
            var cutWeight = 0.0
            for i in 0..<k {
                let row = order[i] * n
                for j in k..<n { cutWeight += graph[row + order[j]] }
            }
            let ncut = cutWeight / volL + cutWeight / volR
            if ncut < bestCut {
                bestCut = ncut
                bestSplit = k
            }
        }
        guard let k = bestSplit, bestCut <= 0.45 else { return [x] }
        let left = order[..<k].map { x[$0] }
        let right = order[k...].map { x[$0] }
        let a = center(left), b = center(right)
        guard timbreDistance(a, b) > 0.50 else { return [x] }
        return split(left, depth: depth + 1) + split(right, depth: depth + 1)
    }

    /// Return a proposal for review. Only unlabelled captions dominated by one
    /// confident group are eligible. Never relabel existing or overlapping speech.
    static func propose(lines: [TranscriptLine], turns: [AcousticTurn], names: [Int: String]) -> [TranscriptLine] {
        var out = lines
        guard turns.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }),
              zip(turns, turns.dropFirst()).allSatisfy({ $0.end <= $1.start + 1e-6 }) else { return lines }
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
            var priorEnd: Double?
            var coverage = 0.0
            for t in turns[cursor...] {
                if t.start >= line.end { break }
                guard let k = t.cluster, k > 0, let confidence = t.confidence, (0.43...1).contains(confidence),
                      group == nil || group == k,
                      priorEnd.map({ t.start - $0 <= 0.115 }) ?? true else { group = nil; break }
                priorEnd = t.end
                coverage += max(0, min(line.end, t.end) - max(line.start, t.start))
                group = k
            }
            guard coverage >= 0.65 * (line.end - line.start), let group,
                  let name = names[group]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name.count <= 80, name.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
            out[index] = .init(start: line.start, end: line.end, speaker: name, text: line.text)
        }
        return out
    }
}

/// Transient decisions only. Rejecting and skipping both leave the caption
/// unknown. The caller must explicitly confirm before any edit reaches Session.
struct SpeakerLabelReview {
    enum Choice { case pending, accepted, rejected }
    let original: [TranscriptLine]
    let suggestions: [TranscriptLine]
    let indexes: [Int]
    private(set) var accepted = Set<Int>()
    private var rejected = Set<Int>()
    private var history: [(Int, Choice)] = []
    var canUndo: Bool { !history.isEmpty }

    init(lines: [TranscriptLine], turns: [AcousticTurn], names: [Int: String]) {
        original = lines
        let proposed = AcousticTurns.propose(lines: lines, turns: turns, names: names)
        suggestions = proposed
        indexes = lines.indices.filter { lines[$0].speaker.isEmpty && !proposed[$0].speaker.isEmpty }
    }

    func choice(_ i: Int) -> Choice {
        if accepted.contains(i) { return .accepted }
        return rejected.contains(i) ? .rejected : .pending
    }

    mutating func choose(_ value: Choice, at i: Int) {
        guard original.indices.contains(i), original[i].speaker.isEmpty,
              !suggestions[i].speaker.isEmpty, value != choice(i) else { return }
        history.append((i, choice(i)))
        set(value, at: i)
    }

    mutating func undo() {
        if let (i, old) = history.popLast() { set(old, at: i) }
    }

    private mutating func set(_ value: Choice, at i: Int) {
        accepted.remove(i)
        rejected.remove(i)
        if value == .accepted { accepted.insert(i) }
        if value == .rejected { rejected.insert(i) }
    }

    func confirmed(ifUnchanged current: [TranscriptLine]) -> [TranscriptLine]? {
        guard !accepted.isEmpty, current == original else { return nil }
        var edits = original
        for i in accepted { edits[i] = suggestions[i] }
        return edits
    }
}
