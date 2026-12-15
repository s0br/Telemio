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

    /// O(n) 3-way Hoare quickselect median (handles duplicates in O(n)), avoiding O(n log n) full sorts.
    private static func quickSelect(_ a: UnsafeMutablePointer<Double>, count: Int, k: Int) -> Double {
        var lo = 0
        var hi = count - 1
        while lo < hi {
            let mid = (lo + hi) >> 1
            // Median-of-3 pivot selection
            var x = a[lo], y = a[mid], z = a[hi]
            if x > y { swap(&x, &y) }
            if y > z { swap(&y, &z) }
            if x > y { swap(&x, &y) }
            let pivot = y
            var lt = lo, i = lo, gt = hi
            while i <= gt {
                let v = a[i]
                if v < pivot {
                    a[i] = a[lt]; a[lt] = v
                    lt &+= 1; i &+= 1
                } else if v > pivot {
                    a[i] = a[gt]; a[gt] = v
                    gt &-= 1
                } else {
                    i &+= 1
                }
            }
            if k < lt {
                hi = lt &- 1
            } else if k > gt {
                lo = gt &+ 1
            } else {
                return pivot
            }
        }
        return a[lo]
    }

    private static func medianInPlace(_ values: inout [Double], minimum: Int = 1) -> Double? {
        let n = values.count
        guard n >= minimum else { return nil }
        if n <= 32 {
            values.sort()
            return (values[(n - 1) >> 1] + values[n >> 1]) * 0.5
        }
        return values.withUnsafeMutableBufferPointer { buf in
            let p = buf.baseAddress!
            let hiIdx = n >> 1
            let hiVal = quickSelect(p, count: n, k: hiIdx)
            if (n & 1) == 1 { return hiVal }
            // After partitioning around hiIdx, every element in 0..<hiIdx is <= hiVal,
            // so the element at (hiIdx - 1) in sorted order is simply max(p[0..<hiIdx]).
            var loVal = p[0]
            for i in 1..<hiIdx {
                if p[i] > loVal { loVal = p[i] }
            }
            return (loVal + hiVal) * 0.5
        }
    }

    /// Fast fixed-precision formatting matching IEEE round-to-even `printf` semantics
    /// without Foundation `NSString` format-string bridging overhead.
    @inline(__always)
    private static func formatFixed1(_ value: Double, signed: Bool = false) -> String {
        let scaled = (value * 10.0).rounded(.toNearestOrEven)
        let isNeg = scaled < 0 || (scaled == 0 && value.sign == .minus)
        let mag = Int64(abs(scaled))
        let whole = mag / 10
        let frac = mag % 10
        let signStr = isNeg ? "-" : (signed ? "+" : "")
        return "\(signStr)\(whole).\(frac)"
    }

    @inline(__always)
    private static func formatFixed2(_ value: Double) -> String {
        let scaled = (value * 100.0).rounded(.toNearestOrEven)
        let isNeg = scaled < 0 || (scaled == 0 && value.sign == .minus)
        let mag = Int64(abs(scaled))
        let whole = mag / 100
        let frac = mag % 100
        let signStr = isNeg ? "-" : ""
        return frac < 10 ? "\(signStr)\(whole).0\(frac)" : "\(signStr)\(whole).\(frac)"
    }

    @inline(__always)
    private static func formatSignedInt(_ value: Double) -> String {
        let rounded = value.rounded(.toNearestOrEven)
        let isNeg = rounded < 0 || (rounded == 0 && value.sign == .minus)
        let mag = Int64(abs(rounded))
        return isNeg ? "-\(mag)" : "+\(mag)"
    }

    private static func median(_ values: [Double], minimum: Int = 1) -> Double? {
        var finite: [Double] = []
        finite.reserveCapacity(values.count)
        for v in values where v.isFinite { finite.append(v) }
        return medianInPlace(&finite, minimum: minimum)
    }

    @inline(__always)
    private static func trimWhitespace(_ s: String) -> String {
        if s.isEmpty { return s }
        if s.utf8.allSatisfy({ $0 < 0x80 }) {
            let bytes = s.utf8
            var start = bytes.startIndex
            var end = bytes.endIndex
            while start < end {
                let b = bytes[start]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) { start = bytes.index(after: start) } else { break }
            }
            while end > start {
                let prev = bytes.index(before: end)
                let b = bytes[prev]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) { end = prev } else { break }
            }
            if start == bytes.startIndex && end == bytes.endIndex { return s }
            return String(s[start..<end])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @inline(__always)
    private static func hasNonWhitespace(_ s: String) -> Bool {
        if s.isEmpty { return false }
        if s.utf8.allSatisfy({ $0 < 0x80 }) {
            for b in s.utf8 {
                if !(b == 0x20 || (b >= 0x09 && b <= 0x0D)) { return true }
            }
            return false
        }
        return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        var isSorted = true
        var allInRange = true
        var prevTime = -Double.infinity
        for p in raw {
            if !(p.time.isFinite && p.time >= 0 && p.time <= through) {
                allInRange = false
            } else {
                if p.time < prevTime { isSorted = false }
                prevTime = p.time
            }
        }
        let points: [VoicePoint]
        if allInRange && isSorted {
            points = raw
        } else {
            var filtered: [VoicePoint] = []
            filtered.reserveCapacity(raw.count)
            for p in raw where p.time.isFinite && p.time >= 0 && p.time <= through {
                filtered.append(p)
            }
            if !isSorted { filtered.sort { $0.time < $1.time } }
            points = filtered
        }
        if let source = points.first?.source {
            for p in points {
                if p.source != source {
                    report.conflictingSources = true
                    return report
                }
            }
            report.source = source
        }
        report.pointsCount = points.count
        var jitter: [Double] = []
        var shimmer: [Double] = []
        var harmonicity: [Double] = []
        var pitchedVals: [Double] = []
        var levelVals: [Double] = []
        let cap = points.count
        jitter.reserveCapacity(cap)
        shimmer.reserveCapacity(cap)
        harmonicity.reserveCapacity(cap)
        pitchedVals.reserveCapacity(cap)
        levelVals.reserveCapacity(cap)
        var rejectedCount = 0
        var pitchCount = 0
        var qualityCount = 0
        for p in points {
            let flags = p.flags
            if !flags.intersection([.clipped, .invalid]).isEmpty {
                rejectedCount += 1
            }
            if flags.isEmpty, let lvl = p.levelDB, lvl.isFinite {
                levelVals.append(lvl)
                if let up = p.usablePitch {
                    pitchCount += 1
                    if up.isFinite { pitchedVals.append(up) }
                    let jOk: Bool
                    if let j = p.jitterPercent, j.isFinite && j >= 0 {
                        jitter.append(j)
                        jOk = true
                    } else { jOk = false }
                    let sOk: Bool
                    if let s = p.shimmerPercent, s.isFinite && s >= 0 {
                        shimmer.append(s)
                        sOk = true
                    } else { sOk = false }
                    if jOk && sOk { qualityCount += 1 }
                    if let h = p.harmonicityDB, h.isFinite { harmonicity.append(h) }
                }
            }
        }
        report.rejectedWindows = rejectedCount
        report.pitchWindows = pitchCount
        report.jitterWindows = jitter.count
        report.shimmerWindows = shimmer.count
        report.harmonicityWindows = harmonicity.count
        report.qualityWindows = qualityCount
        report.jitterPercent = medianInPlace(&jitter, minimum: 3)
        report.shimmerPercent = medianInPlace(&shimmer, minimum: 3)
        report.harmonicityDB = medianInPlace(&harmonicity, minimum: 3)
        report.pitchMedian = medianInPlace(&pitchedVals, minimum: 3)
        report.levelMedian = medianInPlace(&levelVals, minimum: 3)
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
                        report.moments.append(.init(time: start, detail: "Low level  \(formatFixed1(end - start)) s below −45 dBFS"))
                    }
                }
                quiet = nil
            }
            previousPoint = p
        }
        // A cue still in progress can rule out an exclusive measurement.
        // Only completed cues contribute text, labels or delivery statistics.
        var captions: [TranscriptLine] = []
        captions.reserveCapacity(lines.count)
        var captionsSorted = true
        var lastCapStart = -Double.infinity
        for l in lines where l.start.isFinite && l.end.isFinite && l.start >= 0 && l.end > l.start &&
            l.start < through && hasNonWhitespace(l.text) {
            if l.start < lastCapStart { captionsSorted = false }
            lastCapStart = l.start
            captions.append(l)
        }
        if !captionsSorted { captions.sort { $0.start < $1.start } }
        var captionLabels: [String] = []
        captionLabels.reserveCapacity(captions.count)
        var labelToID: [String: Int] = [:]
        var idToLabel: [String] = []
        var captionLabelID: [Int] = []
        captionLabelID.reserveCapacity(captions.count)
        for c in captions {
            let lbl = trimWhitespace(c.speaker)
            captionLabels.append(lbl)
            if lbl.isEmpty {
                captionLabelID.append(-1)
            } else if let existing = labelToID[lbl] {
                captionLabelID.append(existing)
            } else {
                let id = idToLabel.count
                labelToID[lbl] = id
                idToLabel.append(lbl)
                captionLabelID.append(id)
            }
        }

        report.captionOverlaps = overlaps(captions, through: through)
        report.turns = AcousticTurns.analyze(points, excluding: report.captionOverlaps)
        let unfinishedStart = captions.first { $0.end > through }?.start ?? .infinity
        var cues: [String: [TranscriptLine]] = [:]
        var delays: [String: [Double]] = [:]
        var overlappingLabels = Set<String>()
        var active: (label: String, end: Double)?
        for idx in captions.indices {
            let line = captions[idx]
            guard line.end <= through else { continue }
            let label = captionLabels[idx]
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
                        report.moments.append(.init(time: line.start, detail: "Caption overlap  \(last.label) and \(label)  \(formatFixed2(duration)) s"))
                    } else if line.start <= unfinishedStart {
                        delays[label, default: []].append(gap)
                        report.moments.append(.init(time: line.start, detail: "Caption handoff  \(last.label) → \(label)  \(formatFixed2(gap)) s"))
                    }
                } else if gap >= 0.5 && line.start <= unfinishedStart {
                    report.moments.append(.init(time: last.end, detail: "Caption gap  \(formatFixed2(gap)) s"))
                }
                if last.end > line.end { continue }
            }
            active = (label, line.end)
        }
        // A 100 ms window must lie wholly within a single labelled cue and
        // intersect no other cue, even if the other speaker is unknown.
        var exclusiveIdxByID = Array(repeating: [Int](), count: idToLabel.count)
        // The two furthest-reaching ends among already-opened cues suffice
        // to decide exclusivity, even in a heavily nested transcript.
        var next = 0, overlap = 0
        var leading: Int?
        var secondEnd = -Double.infinity
        points.withUnsafeBufferPointer { ptsBuf in
            let pts = ptsBuf.baseAddress
            for pIdx in 0..<ptsBuf.count {
                if (pIdx & 255) == 0 && Task.isCancelled { return }
                guard let pts else { break }
                let pTime = pts[pIdx].time
                let start = pTime - 0.1
                while next < captions.count, captions[next].start < pTime - 1e-7 {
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
                if overlap < report.captionOverlaps.count, report.captionOverlaps[overlap].lowerBound < pTime - 1e-7 {
                    report.overlappingWindows += 1
                }
                guard let index = leading, secondEnd <= start + 1e-7,
                      pts[pIdx].flags.intersection([.clipped, .invalid]).isEmpty else { continue }
                let line = captions[index]
                guard line.end <= through else { continue }
                let labelID = captionLabelID[index]
                if labelID >= 0 && line.start <= start + 1e-7 && pTime <= line.end + 1e-7 {
                    exclusiveIdxByID[labelID].append(pIdx)
                }
            }
        }
        if Task.isCancelled { return Self() }
        for (label, group) in cues {
            var stats = describe(group, label: label)
            if var dList = delays[label] {
                stats.responseDelay = medianInPlace(&dList)
            }
            let sampleIndices = labelToID[label].map { exclusiveIdxByID[$0] } ?? []
            stats.exclusiveWindows = sampleIndices.count
            stats.hasCaptionOverlap = overlappingLabels.contains(label)
            var pitch: [Double] = []
            var levels: [Double] = []
            pitch.reserveCapacity(sampleIndices.count)
            levels.reserveCapacity(sampleIndices.count)
            var pitchSum = 0.0
            points.withUnsafeBufferPointer { ptsBuf in
                guard let pts = ptsBuf.baseAddress else { return }
                for idx in sampleIndices {
                    if let hz = pts[idx].usablePitch, hz.isFinite {
                        pitch.append(hz)
                        pitchSum += hz
                    }
                    if let l = pts[idx].levelDB, l.isFinite {
                        levels.append(l)
                    }
                }
            }
            if pitch.count >= 5 {
                let mean = pitchSum / Double(pitch.count)
                var sqSum = 0.0
                for hz in pitch {
                    let d = hz - mean
                    sqSum += d * d
                }
                stats.pitchSD = (sqSum / Double(pitch.count)).squareRoot()
            }
            stats.pitchHz = medianInPlace(&pitch, minimum: 5)
            stats.levelDB = medianInPlace(&levels, minimum: 5)
            stats.changes = shifts(points, indices: sampleIndices, label: label)
            report.moments.append(contentsOf: stats.changes)
            report.speakers.append(stats)
        }
        report.speakers.sort { $0.seconds == $1.seconds ? $0.label < $1.label : $0.seconds > $1.seconds }
        report.moments.sort { $0.time < $1.time }
        return report
    }

    @inline(__always)
    private static func sortedInsertRaw(_ arr: UnsafeMutablePointer<Double>, count: inout Int, _ value: Double) {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if arr[mid] < value { lo = mid &+ 1 } else { hi = mid }
        }
        if lo < count {
            memmove(arr.advanced(by: lo &+ 1), arr.advanced(by: lo), (count &- lo) &* MemoryLayout<Double>.stride)
        }
        arr[lo] = value
        count &+= 1
    }

    @inline(__always)
    private static func sortedRemoveRaw(_ arr: UnsafeMutablePointer<Double>, count: inout Int, _ value: Double) {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if arr[mid] < value { lo = mid &+ 1 } else { hi = mid }
        }
        if lo < count && arr[lo] == value {
            let moveCount = count &- lo &- 1
            if moveCount > 0 {
                memmove(arr.advanced(by: lo), arr.advanced(by: lo &+ 1), moveCount &* MemoryLayout<Double>.stride)
            }
            count &-= 1
        }
    }

    @inline(__always)
    private static func median3(_ a: Double, _ b: Double, _ c: Double) -> Double {
        var x = a, y = b, z = c
        if x > y { swap(&x, &y) }
        if y > z { swap(&y, &z) }
        if x > y { swap(&x, &y) }
        return y
    }

    /// Compare 300 ms against up to 30 preceding pitched windows for this same
    /// source. A dropout or a long pause invalidates the comparison.
    private static func shifts(_ points: [VoicePoint], indices: [Int]? = nil, label: String) -> [VoiceMoment] {
        // Stack-allocated 33-slot ring + incrementally maintained sorted baseline (<= 30 elements)
        // with raw pointer borrowing (zero VoicePoint ARC retains, zero Array CoW checks).
        let ringCap = 33
        let total = indices?.count ?? points.count
        guard total >= 13 else { return [] }
        var result: [VoiceMoment] = []
        points.withUnsafeBufferPointer { ptsBuf in
            guard let pts = ptsBuf.baseAddress else { return }
            withUnsafeTemporaryAllocation(of: Double.self, capacity: ringCap * 3 + 64) { mem in
                let base = mem.baseAddress!
                let times = base
                let pitches = base.advanced(by: ringCap)
                let levels = base.advanced(by: ringCap * 2)
                let sortedPitch = base.advanced(by: ringCap * 3)
                let sortedLevel = base.advanced(by: ringCap * 3 + 32)

                var head = 0
                var count = 0
                var baseCount = 0
                var nextMarker = 0.0
                var prevIdx = -1

                @inline(__always)
                func step(_ pIdx: Int) {
                    let pTime = pts[pIdx].time
                    let pFlags = pts[pIdx].flags
                    if !pFlags.intersection([.invalid, .clipped]).isEmpty ||
                        (prevIdx >= 0 && !pts[pIdx].follows(pts[prevIdx])) {
                        head = 0; count = 0; baseCount = 0
                        nextMarker = 0
                    }
                    prevIdx = pIdx
                    guard let hz = pts[pIdx].usablePitch, hz.isFinite, hz > 0,
                          let level = pts[pIdx].levelDB, level.isFinite else { return }
                    if count > 0 {
                        var lastSlot = head &+ count &- 1
                        if lastSlot >= ringCap { lastSlot &-= ringCap }
                        if pTime - times[lastSlot] > 15 {
                            head = 0; count = 0; baseCount = 0
                        }
                    }
                    if count == ringCap {
                        var dummyCount = baseCount
                        sortedRemoveRaw(sortedPitch, count: &baseCount, pitches[head])
                        sortedRemoveRaw(sortedLevel, count: &dummyCount, levels[head])
                        var moveIdx = head &+ (ringCap - 3)
                        if moveIdx >= ringCap { moveIdx &-= ringCap }
                        sortedInsertRaw(sortedPitch, count: &baseCount, pitches[moveIdx])
                        sortedInsertRaw(sortedLevel, count: &dummyCount, levels[moveIdx])
                        times[head] = pTime
                        pitches[head] = hz
                        levels[head] = level
                        head &+= 1
                        if head == ringCap { head = 0 }
                    } else {
                        var slot = head &+ count
                        if slot >= ringCap { slot &-= ringCap }
                        times[slot] = pTime
                        pitches[slot] = hz
                        levels[slot] = level
                        count &+= 1
                        if count >= 4 {
                            var moveIdx = head &+ count &- 4
                            if moveIdx >= ringCap { moveIdx &-= ringCap }
                            var dummyCount = baseCount
                            sortedInsertRaw(sortedPitch, count: &baseCount, pitches[moveIdx])
                            sortedInsertRaw(sortedLevel, count: &dummyCount, levels[moveIdx])
                        }
                    }
                    guard pTime >= nextMarker, count >= 13 else { return }
                    var i0 = head &+ count &- 3
                    if i0 >= ringCap { i0 &-= ringCap }
                    let firstTime = times[i0]
                    guard pTime - firstTime <= 0.22 else { return }
                    let midLo = (baseCount &- 1) >> 1
                    let midHi = baseCount >> 1
                    let baseline = (sortedPitch[midLo] + sortedPitch[midHi]) * 0.5
                    let intensity = (sortedLevel[midLo] + sortedLevel[midHi]) * 0.5
                    var i1 = i0 &+ 1; if i1 == ringCap { i1 = 0 }
                    var i2 = i1 &+ 1; if i2 == ringCap { i2 = 0 }
                    let current = median3(pitches[i0], pitches[i1], pitches[i2])
                    let levelNow = median3(levels[i0], levels[i1], levels[i2])
                    let shift = (current / baseline - 1) * 100
                    let delta = levelNow - intensity
                    guard abs(shift) >= 20 || abs(delta) >= 6 else { return }
                    let text = "\(label)  pitch \(formatSignedInt(shift))%  level \(formatFixed1(delta, signed: true)) dB"
                    result.append(.init(time: firstTime - 0.1, detail: text))
                    nextMarker = pTime + 1.5
                }

                if let indices {
                    indices.withUnsafeBufferPointer { idxBuf in
                        for k in 0..<idxBuf.count { step(idxBuf[k]) }
                    }
                } else {
                    for k in 0..<ptsBuf.count { step(k) }
                }
            }
        }
        return result
    }

    private static let fillerWords: Set<Substring> = ["um", "uh", "erm", "hmm", "umm", "uhh"]

    private static func describe(_ lines: [TranscriptLine], label: String) -> SpeakerStats {
        var stats = SpeakerStats(label: label)
        var end = 0.0
        var rates: [(words: Int, span: Double)] = []
        rates.reserveCapacity(lines.count)
        for line in lines {
            let lowered = line.text.lowercased()
            let words = lowered.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            stats.words += words.count
            var prev: Substring?
            for w in words {
                if fillerWords.contains(w) { stats.fillers += 1 }
                if let a = prev {
                    if a == w { stats.repetitions += 1 }
                    if (a == "i" && w == "mean") || (a == "sorry" && w == "i") { stats.restarts += 1 }
                }
                prev = w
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
