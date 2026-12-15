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
    /// Stack-allocated 13-component acoustic feature vector (12 spectral bands + log2 pitch),
    /// eliminating per-frame heap array allocations and ARC traffic across 1-hour scans.
    private struct FeatureVec {
        var v0: SIMD4<Double>
        var v1: SIMD4<Double>
        var v2: SIMD4<Double>
        var pitch: Double

        @inline(__always)
        subscript(index: Int) -> Double {
            get {
                switch index {
                case 0: return v0[0]; case 1: return v0[1]; case 2: return v0[2]; case 3: return v0[3]
                case 4: return v1[0]; case 5: return v1[1]; case 6: return v1[2]; case 7: return v1[3]
                case 8: return v2[0]; case 9: return v2[1]; case 10: return v2[2]; case 11: return v2[3]
                default: return pitch
                }
            }
            set {
                switch index {
                case 0: v0[0] = newValue; case 1: v0[1] = newValue; case 2: v0[2] = newValue; case 3: v0[3] = newValue
                case 4: v1[0] = newValue; case 5: v1[1] = newValue; case 6: v1[2] = newValue; case 7: v1[3] = newValue
                case 8: v2[0] = newValue; case 9: v2[1] = newValue; case 10: v2[2] = newValue; case 11: v2[3] = newValue
                default: pitch = newValue
                }
            }
        }

        static let zero = FeatureVec(v0: .zero, v1: .zero, v2: .zero, pitch: 0)
    }

    private struct Segment {
        var start: Double
        var end: Double
        var vector: FeatureVec?
        let continuity: Int
        let runID: Int
    }

    /// Exclusions are source-time ranges in ascending order, merged by
    /// AcousticReport. Never train a voice group on a known caption overlap.
    static func analyze(_ points: [VoicePoint], excluding overlaps: [Range<Double>] = []) -> [AcousticTurn] {
        guard let input = points.first?.source, points.allSatisfy({ $0.source == input }) else { return [] }
        var runs: [(start: Int, end: Int, continuity: Int)] = []
        var runStart = -1
        var runEnd = 0
        var runCount = 0
        var previous: VoicePoint?
        var overlap = 0
        var continuity = 0
        var runIndices: [Int] = []
        runIndices.reserveCapacity(points.count)
        func flushRun() {
            if runCount >= 3 {
                runs.append((runStart, runEnd, continuity))
            }
            runStart = -1
            runCount = 0
        }
        var cancelCheck = 0
        for pointIdx in points.indices {
            let point = points[pointIdx]
            cancelCheck &+= 1
            if (cancelCheck & 255) == 0 && Task.isCancelled { return [] }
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
                if runCount > 0, point.time - points[runIndices[runEnd - 1]].time > 0.46 { flushRun() }
                if runCount == 0 { runStart = runIndices.count }
                runIndices.append(pointIdx)
                runEnd = runIndices.count
                runCount += 1
            } else if point.quiet(below: -45) == true {
                flushRun()
            }
        }
        flushRun()
        if Task.isCancelled { return [] }

        // Split continuous runs at strong acoustic change points (requiring both
        // overall and timbre divergence so pitch shifts never split one voice),
        // then partition into balanced 5-8 frame chunks to avoid orphan tails.
        var segments: [Segment] = []
        var runID = 0
        var medianScratch: [Double] = []
        medianScratch.reserveCapacity(128)
        var vectors: [FeatureVec] = []
        var win5: [FeatureVec] = []
        var changeScores: [Double] = []
        var candidateIndices: [Int] = []
        var boundaries: [Int] = []

        for (rStart, rEnd, runContinuity) in runs {
            guard !Task.isCancelled else { return [] }
            let count = rEnd - rStart
            vectors.removeAll(keepingCapacity: true)
            if vectors.capacity < count { vectors.reserveCapacity(count) }
            for idx in rStart..<rEnd {
                vectors.append(frameVector(points[runIndices[idx]]))
            }

            boundaries.removeAll(keepingCapacity: true)
            boundaries.append(0)
            if count >= 10 {
                changeScores.removeAll(keepingCapacity: true)
                if changeScores.capacity < count { changeScores.reserveCapacity(count) }
                changeScores.append(contentsOf: repeatElement(0.0, count: count))
                candidateIndices.removeAll(keepingCapacity: true)

                // Precompute each 5-frame median ONCE instead of twice (leftCenter[k+5] == rightCenter[k]).
                let nWin5 = count - 4
                win5.removeAll(keepingCapacity: true)
                if win5.capacity < nWin5 { win5.reserveCapacity(nWin5) }
                vectors.withUnsafeBufferPointer { vBuf in
                    let vp = vBuf.baseAddress!
                    for i in 0..<nWin5 {
                        win5.append(center5Ptr(vp, start: i))
                    }
                    win5.withUnsafeBufferPointer { wBuf in
                        let wp = wBuf.baseAddress!
                        for k in 3..<(count - 2) {
                            let leftCenter = k >= 5 ? wp[k - 5] : centerSmallPtr(vp, start: 0, end: k)
                            let rightCenter = (k + 5 <= count) ? wp[k] : centerSmallPtr(vp, start: k, end: count)
                            let overall = distance(leftCenter, rightCenter)
                            if overall > 0.85 && timbreDistance(leftCenter, rightCenter) > 0.60 {
                                changeScores[k] = overall
                                candidateIndices.append(k)
                            }
                        }
                    }
                }
                var lastBoundary = 0
                for k in candidateIndices {
                    guard k - lastBoundary >= 5, count - k >= 5 else { continue }
                    let score = changeScores[k]
                    let lo = max(0, k - 3)
                    let hi = min(count - 1, k + 3)
                    var isLocalPeak = true
                    for j in lo...hi where score < changeScores[j] {
                        isLocalPeak = false
                        break
                    }
                    if isLocalPeak {
                        boundaries.append(k)
                        lastBoundary = k
                    }
                }
            }
            boundaries.append(count)

            for idx in 0..<(boundaries.count - 1) {
                let bLo = boundaries[idx]
                let bHi = boundaries[idx + 1]
                let sliceCount = bHi - bLo
                guard sliceCount >= 3 else { continue }
                runID += 1
                if sliceCount < 10 {
                    let vector: FeatureVec? = sliceCount >= 5 ? centerRange(vectors, start: bLo, end: bHi, scratch: &medianScratch) : nil
                    segments.append(.init(start: points[runIndices[rStart + bLo]].refinedQuietEnd,
                                          end: points[runIndices[rStart + bHi - 1]].refinedQuietStart,
                                          vector: vector, continuity: runContinuity, runID: runID))
                } else {
                    var chunks = max(2, Int(ceil(Double(sliceCount) / 8.0)))
                    while sliceCount / chunks < 5 && chunks > 1 { chunks -= 1 }
                    for chunkIndex in 0..<chunks {
                        let lo = bLo + chunkIndex * sliceCount / chunks
                        let hi = bLo + (chunkIndex + 1) * sliceCount / chunks
                        let chunkCount = hi - lo
                        let vector: FeatureVec? = chunkCount >= 5 ? centerRange(vectors, start: lo, end: hi, scratch: &medianScratch) : nil
                        segments.append(.init(start: points[runIndices[rStart + lo]].refinedQuietEnd,
                                              end: points[runIndices[rStart + hi - 1]].refinedQuietStart,
                                              vector: vector, continuity: runContinuity, runID: runID))
                    }
                }
            }
        }

        var usableIndices: [Int] = []
        usableIndices.reserveCapacity(segments.count)
        for i in segments.indices where segments[i].vector != nil {
            usableIndices.append(i)
        }
        let usableCount = usableIndices.count
        let n = min(96, usableCount)
        var landmarks: [FeatureVec] = []
        landmarks.reserveCapacity(n)
        for k in 0..<n {
            landmarks.append(segments[usableIndices[k * usableCount / n]].vector!)
        }
        var centers: [FeatureVec] = n >= 3 ? split(landmarks, depth: 0, scratch: &medianScratch).map {
            centerAll($0, scratch: &medianScratch)
        } : []

        // Refine centers over all usable segments via bounded k-medians, then
        // merge any centers that no longer have genuine vocal-tract timbre separation.
        if centers.count >= 2 {
            var buckets = Array(repeating: [FeatureVec](), count: centers.count)
            for _ in 0..<3 {
                guard !Task.isCancelled else { return [] }
                if buckets.count != centers.count {
                    buckets = Array(repeating: [FeatureVec](), count: centers.count)
                } else {
                    for b in buckets.indices { buckets[b].removeAll(keepingCapacity: true) }
                }
                for segIdx in usableIndices {
                    let vec = segments[segIdx].vector!
                    var bestIndex = 0
                    var bestDistance = Double.infinity
                    for index in centers.indices {
                        let d = distance(vec, centers[index])
                        if d < bestDistance { bestDistance = d; bestIndex = index }
                    }
                    if bestDistance < 1.25 { buckets[bestIndex].append(vec) }
                }
                var updated: [FeatureVec] = []
                updated.reserveCapacity(centers.count)
                for index in buckets.indices {
                    let members = buckets[index]
                    if members.count >= 2 { updated.append(centerAll(members, scratch: &medianScratch)) }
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
                            centers[i] = FeatureVec(
                                v0: 0.5 * (centers[i].v0 + centers[j].v0),
                                v1: 0.5 * (centers[i].v1 + centers[j].v1),
                                v2: 0.5 * (centers[i].v2 + centers[j].v2),
                                pitch: 0.5 * (centers[i].pitch + centers[j].pitch)
                            )
                            centers.remove(at: j)
                            merged = true
                            break outer
                        }
                    }
                }
            }
        }

        var assignments = Array<(cluster: Int?, confidence: Double?)>(repeating: (nil, nil), count: segments.count)
        let centerCount = centers.count
        if centerCount > 0 {
            for idx in segments.indices {
                guard let vec = segments[idx].vector else { continue }
                var bestIdx = 0
                var bestD = Double.infinity
                var secondD = Double.infinity
                for c in 0..<centerCount {
                    let d = distance(vec, centers[c])
                    if d < bestD {
                        secondD = bestD
                        bestD = d
                        bestIdx = c
                    } else if d < secondD {
                        secondD = d
                    }
                }
                if bestD < 1.14 {
                    let margin = centerCount > 1 ? 1 - bestD / max(0.001, secondD) : 1
                    if margin > 0.26 {
                        assignments[idx] = (bestIdx, min(1 - bestD / 1.55, margin))
                    }
                }
            }
        }
        // Rescue borderline vowel segments inside an acoustically homogeneous run
        // only when every confident segment in that same run agrees on the cluster.
        // Snapshot first-pass support once. Rescued chunks must never become
        // evidence for further rescues. This also avoids rescanning a full
        // long recording for each low-margin segment.
        var support: [Int: Int] = [:] // positive cluster index, or -1 if mixed
        support.reserveCapacity(runID)
        for i in segments.indices {
            if let group = assignments[i].cluster {
                let r = segments[i].runID
                if let existing = support[r] {
                    if existing != group { support[r] = -1 }
                } else {
                    support[r] = group
                }
            }
        }
        if centerCount > 0 {
            for idx in segments.indices where assignments[idx].cluster == nil {
                guard let vec = segments[idx].vector else { continue }
                if (idx & 255) == 0 && Task.isCancelled { return [] }
                let run = segments[idx].runID
                guard let supportedGroup = support[run], supportedGroup >= 0 else { continue }
                var bestIdx = 0
                var bestD = Double.infinity
                var secondD = Double.infinity
                for c in 0..<centerCount {
                    let d = distance(vec, centers[c])
                    if d < bestD {
                        secondD = bestD
                        bestD = d
                        bestIdx = c
                    } else if d < secondD {
                        secondD = d
                    }
                }
                guard bestIdx == supportedGroup, bestD < 1.14 else { continue }
                let margin = centerCount > 1 ? 1 - bestD / max(0.001, secondD) : 1
                guard margin > 0.14 else { continue }
                assignments[idx] = (bestIdx, min(1 - bestD / 1.55, margin))
            }
        }

        var turns: [AcousticTurn] = []
        turns.reserveCapacity(segments.count)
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

    @inline(__always)
    private static func frameVector(_ point: VoicePoint) -> FeatureVec {
        let p = 12 * log2((point.pitchHz ?? 150) / 150)
        if let bands = point.spectrum, bands.count >= 12 {
            return FeatureVec(
                v0: SIMD4(Double(bands[0]), Double(bands[1]), Double(bands[2]), Double(bands[3])),
                v1: SIMD4(Double(bands[4]), Double(bands[5]), Double(bands[6]), Double(bands[7])),
                v2: SIMD4(Double(bands[8]), Double(bands[9]), Double(bands[10]), Double(bands[11])),
                pitch: p
            )
        }
        return FeatureVec(v0: .zero, v1: .zero, v2: .zero, pitch: p)
    }

    /// Branchless SIMD4 sorting network for exact median of 3, 4, or 5 vectors across all 12 bands + pitch.
    @inline(__always)
    private static func minmax4(_ a: inout SIMD4<Double>, _ b: inout SIMD4<Double>) {
        let lo = pointwiseMin(a, b)
        let hi = pointwiseMax(a, b)
        a = lo; b = hi
    }

    @inline(__always)
    private static func minmax1(_ a: inout Double, _ b: inout Double) {
        let lo = min(a, b)
        let hi = max(a, b)
        a = lo; b = hi
    }

    @inline(__always)
    private static func median3v(_ x0: SIMD4<Double>, _ x1: SIMD4<Double>, _ x2: SIMD4<Double>) -> SIMD4<Double> {
        var a = x0, b = x1, c = x2
        minmax4(&a, &b); minmax4(&b, &c); minmax4(&a, &b)
        return b
    }

    @inline(__always)
    private static func median4v(_ x0: SIMD4<Double>, _ x1: SIMD4<Double>, _ x2: SIMD4<Double>, _ x3: SIMD4<Double>) -> SIMD4<Double> {
        var a = x0, b = x1, c = x2, d = x3
        minmax4(&a, &b); minmax4(&c, &d); minmax4(&a, &c); minmax4(&b, &d)
        return (b + c) * 0.5
    }

    @inline(__always)
    private static func median5v(_ x0: SIMD4<Double>, _ x1: SIMD4<Double>, _ x2: SIMD4<Double>, _ x3: SIMD4<Double>, _ x4: SIMD4<Double>) -> SIMD4<Double> {
        var a = x0, b = x1, c = x2, d = x3, e = x4
        minmax4(&a, &b); minmax4(&c, &d); minmax4(&a, &c); minmax4(&b, &d)
        minmax4(&b, &e); minmax4(&b, &c); minmax4(&c, &e)
        return c
    }

    @inline(__always)
    private static func center5Ptr(_ vp: UnsafePointer<FeatureVec>, start: Int) -> FeatureVec {
        let p0 = vp[start], p1 = vp[start + 1], p2 = vp[start + 2], p3 = vp[start + 3], p4 = vp[start + 4]
        var a = p0.pitch, b = p1.pitch, c = p2.pitch, d = p3.pitch, e = p4.pitch
        minmax1(&a, &b); minmax1(&c, &d); minmax1(&a, &c); minmax1(&b, &d)
        minmax1(&b, &e); minmax1(&b, &c); minmax1(&c, &e)
        return FeatureVec(
            v0: median5v(p0.v0, p1.v0, p2.v0, p3.v0, p4.v0),
            v1: median5v(p0.v1, p1.v1, p2.v1, p3.v1, p4.v1),
            v2: median5v(p0.v2, p1.v2, p2.v2, p3.v2, p4.v2),
            pitch: c
        )
    }

    @inline(__always)
    private static func centerSmallPtr(_ vp: UnsafePointer<FeatureVec>, start: Int, end: Int) -> FeatureVec {
        let count = end - start
        switch count {
        case 5:
            return center5Ptr(vp, start: start)
        case 4:
            let p0 = vp[start], p1 = vp[start + 1], p2 = vp[start + 2], p3 = vp[start + 3]
            var a = p0.pitch, b = p1.pitch, c = p2.pitch, d = p3.pitch
            minmax1(&a, &b); minmax1(&c, &d); minmax1(&a, &c); minmax1(&b, &d)
            return FeatureVec(
                v0: median4v(p0.v0, p1.v0, p2.v0, p3.v0),
                v1: median4v(p0.v1, p1.v1, p2.v1, p3.v1),
                v2: median4v(p0.v2, p1.v2, p2.v2, p3.v2),
                pitch: (b + c) * 0.5
            )
        case 3:
            let p0 = vp[start], p1 = vp[start + 1], p2 = vp[start + 2]
            var a = p0.pitch, b = p1.pitch, c = p2.pitch
            minmax1(&a, &b); minmax1(&b, &c); minmax1(&a, &b)
            return FeatureVec(
                v0: median3v(p0.v0, p1.v0, p2.v0),
                v1: median3v(p0.v1, p1.v1, p2.v1),
                v2: median3v(p0.v2, p1.v2, p2.v2),
                pitch: b
            )
        case 2:
            let p0 = vp[start], p1 = vp[start + 1]
            return FeatureVec(
                v0: (p0.v0 + p1.v0) * 0.5,
                v1: (p0.v1 + p1.v1) * 0.5,
                v2: (p0.v2 + p1.v2) * 0.5,
                pitch: (p0.pitch + p1.pitch) * 0.5
            )
        default:
            return vp[start]
        }
    }

    /// Branchless SIMD4 insertion-sort median for chunk sizes 6..9 (zero Swift sort dispatch, zero switch).
    @inline(__always)
    private static func centerMediumPtr(_ vp: UnsafePointer<FeatureVec>, start: Int, count: Int) -> FeatureVec {
        // Bubble/odd-even SIMD4 network over at most 9 elements in registers (array of 9 SIMD4s on stack).
        @inline(__always)
        func medianV(_ extract: (FeatureVec) -> SIMD4<Double>) -> SIMD4<Double> {
            var a = (extract(vp[start]), extract(vp[start + 1]), extract(vp[start + 2]),
                     extract(vp[start + 3]), extract(vp[start + 4]), extract(vp[start + 5]),
                     count > 6 ? extract(vp[start + 6]) : .zero,
                     count > 7 ? extract(vp[start + 7]) : .zero,
                     count > 8 ? extract(vp[start + 8]) : .zero)
            return withUnsafeMutablePointer(to: &a) { ptr in
                let p = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: SIMD4<Double>.self)
                for i in 1..<count {
                    var j = i
                    while j > 0 {
                        let lo = pointwiseMin(p[j - 1], p[j])
                        let hi = pointwiseMax(p[j - 1], p[j])
                        p[j - 1] = lo
                        p[j] = hi
                        j &-= 1
                    }
                }
                return (p[(count - 1) >> 1] + p[count >> 1]) * 0.5
            }
        }
        var ps = (vp[start].pitch, vp[start + 1].pitch, vp[start + 2].pitch,
                  vp[start + 3].pitch, vp[start + 4].pitch, vp[start + 5].pitch,
                  count > 6 ? vp[start + 6].pitch : 0.0,
                  count > 7 ? vp[start + 7].pitch : 0.0,
                  count > 8 ? vp[start + 8].pitch : 0.0)
        let pitchMed = withUnsafeMutablePointer(to: &ps) { ptr -> Double in
            let p = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: Double.self)
            for i in 1..<count {
                let key = p[i]
                var j = i - 1
                while j >= 0 && p[j] > key {
                    p[j + 1] = p[j]
                    j -= 1
                }
                p[j + 1] = key
            }
            return (p[(count - 1) >> 1] + p[count >> 1]) * 0.5
        }
        return FeatureVec(
            v0: medianV(\.v0),
            v1: medianV(\.v1),
            v2: medianV(\.v2),
            pitch: pitchMed
        )
    }

    private static func centerRange(_ vectors: [FeatureVec], start: Int, end: Int,
                                    scratch: inout [Double]) -> FeatureVec {
        let count = end - start
        if count <= 5 {
            return vectors.withUnsafeBufferPointer { centerSmallPtr($0.baseAddress!, start: start, end: end) }
        }
        if count <= 9 {
            return vectors.withUnsafeBufferPointer { centerMediumPtr($0.baseAddress!, start: start, count: count) }
        }
        var out = FeatureVec.zero
        if scratch.capacity < count { scratch.reserveCapacity(count) }
        for dim in 0..<13 {
            scratch.removeAll(keepingCapacity: true)
            for i in start..<end { scratch.append(vectors[i][dim]) }
            scratch.sort()
            out[dim] = (scratch[(count - 1) >> 1] + scratch[count >> 1]) * 0.5
        }
        return out
    }

    private static func centerAll(_ vectors: [FeatureVec], scratch: inout [Double]) -> FeatureVec {
        centerRange(vectors, start: 0, end: vectors.count, scratch: &scratch)
    }

    @inline(__always)
    private static func timbreDistance(_ a: FeatureVec, _ b: FeatureVec) -> Double {
        let d0 = a.v0 - b.v0
        let d1 = a.v1 - b.v1
        let d2 = a.v2 - b.v2
        let sq = d0 * d0 + d1 * d1 + d2 * d2
        return sqrt((sq[0] + sq[1] + sq[2] + sq[3]) * (1.0 / (81.0 * 12.0)))
    }

    @inline(__always)
    private static func distance(_ a: FeatureVec, _ b: FeatureVec) -> Double {
        let d0 = a.v0 - b.v0
        let d1 = a.v1 - b.v1
        let d2 = a.v2 - b.v2
        let sq = d0 * d0 + d1 * d1 + d2 * d2
        let pitch = (a.pitch - b.pitch) * (1.0 / 11.0)
        return sqrt((sq[0] + sq[1] + sq[2] + sq[3]) * (1.0 / (81.0 * 12.0)) + pitch * pitch)
    }

    /// Second eigenvector of the random-walk matrix, orthogonal to the constant
    /// eigenvector under the degree-weighted inner product. Sweep sorted values
    /// for minimum Normalized Cut to handle imbalanced and 3+ speaker calls,
    /// requiring both a clean graph cut and a timbre difference so a pitch jump
    /// alone cannot split a voice.
    private static func split(_ x: [FeatureVec], depth: Int, scratch: inout [Double]) -> [[FeatureVec]] {
        let n = x.count
        guard n >= 6, depth < 3, !Task.isCancelled else { return [x] }
        var distances = Array(repeating: 0.0, count: n * n)
        var graph = Array(repeating: 0.0, count: n * n)
        var degree = Array(repeating: 0.0, count: n)
        var seed = 0
        var farthest = 0.0
        for i in 0..<n {
            let xi = x[i]
            let rowI = i * n
            for j in 0..<i {
                let d = distance(xi, x[j])
                distances[rowI + j] = d
                distances[j * n + i] = d
                if d > farthest { farthest = d; seed = i }
                let affinity = max(0.00001, exp(-d * d / 0.25))
                graph[rowI + j] = affinity
                graph[j * n + i] = affinity
                degree[i] += affinity
                degree[j] += affinity
            }
        }
        guard farthest > 0.68 else { return [x] }
        var total = 0.0
        for i in 0..<n { total += degree[i] }
        var v = [Double](repeating: 0, count: n)
        let seedRow = seed * n
        for i in 0..<n { v[i] = distances[seedRow + i] }
        var eigenvalue = 0.0
        var next = v
        for _ in 0..<36 {
            guard !Task.isCancelled else { return [x] }
            var weighted = 0.0
            for i in 0..<n { weighted += degree[i] * v[i] }
            let mean = weighted / total
            var scale = 0.0
            for i in 0..<n {
                let shifted = v[i] - mean
                v[i] = shifted
                scale += degree[i] * shifted * shifted
            }
            guard scale > 1e-12 else { return [x] }
            let invNorm = 1.0 / sqrt(scale)
            for i in 0..<n { v[i] *= invNorm }
            eigenvalue = 0
            for i in 0..<n {
                var sum = 0.0
                let row = i * n
                for j in 0..<n { sum += graph[row + j] * v[j] }
                next[i] = sum / degree[i]
                eigenvalue += v[i] * sum
            }
            swap(&v, &next)
        }
        guard eigenvalue > 0.56 else { return [x] }
        let order = (0..<n).sorted { v[$0] < v[$1] }

        // Incremental O(n^2) Normalized Cut sweep across sorted Fiedler order.
        var volL = 0.0
        for idx in 0..<3 { volL += degree[order[idx]] }
        var volR = total - volL
        var cutWeight = 0.0
        for i in 0..<3 {
            let row = order[i] * n
            for j in 3..<n { cutWeight += graph[row + order[j]] }
        }
        var bestCut = Double.infinity
        var bestSplit: Int?
        for k in 3...(n - 3) {
            if volL > 0 && volR > 0 {
                let ncut = cutWeight / volL + cutWeight / volR
                if ncut < bestCut {
                    bestCut = ncut
                    bestSplit = k
                }
            }
            if k < n - 3 {
                let u = order[k]
                let rowU = u * n
                let du = degree[u]
                volL += du
                volR -= du
                var toL = 0.0
                for i in 0..<k { toL += graph[rowU + order[i]] }
                var toR = 0.0
                for j in (k + 1)..<n { toR += graph[rowU + order[j]] }
                cutWeight += toR - toL
            }
        }
        guard let k = bestSplit, bestCut <= 0.45 else { return [x] }
        var left: [FeatureVec] = []
        left.reserveCapacity(k)
        for i in 0..<k { left.append(x[order[i]]) }
        var right: [FeatureVec] = []
        right.reserveCapacity(n - k)
        for i in k..<n { right.append(x[order[i]]) }
        let a = centerAll(left, scratch: &scratch), b = centerAll(right, scratch: &scratch)
        guard timbreDistance(a, b) > 0.50 else { return [x] }
        return split(left, depth: depth + 1, scratch: &scratch) + split(right, depth: depth + 1, scratch: &scratch)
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
