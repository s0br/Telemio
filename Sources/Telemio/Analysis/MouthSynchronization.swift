import Foundation

/// Shared by offline evaluation and opt-in review. Compare lip aperture with the mono level
/// envelope. No names, role inference, cross-window identity or face templates.
struct MouthSynchronization {
    struct Window: Decodable {
        let start, end: Double
        var target: Point?
        struct Point: Decodable { let x, y: Double }
        // Only independently known exclusions, e.g. operator-marked dubbing.
        // These cases are reported separately from measured abstentions.
        var exclude: Bool? = nil
    }

    enum Outcome {
        case unknown
        case candidate(box: CGRect, lagMS: Int)
    }

    struct Candidate: Sendable {
        let track: Int
        let box: CGRect
        let lagMS: Int   // positive means the lip movement followed the audio
        let score: Double
        let pairedBins: Int
    }

    struct Assessment: Sendable {
        enum Refusal: String, Sendable {
            case excluded = "Excluded by the reviewer."
            case discontinuous = "Source changed, scene cut or timing gap."
            case missingAudio = "Too few usable audio windows."
            case missingVideo = "Too little continuous mouth tracking."
            case quiet = "Too few pitched audio windows."
            case weak = "No stable match in both halves of the turn."
            case ambiguous = "Competing tracks have similar timing."
        }
        let expectedBins, audioBins, mouthBins, pitchedBins: Int
        let ranked: [Candidate]
        let refusal: Refusal?
        var suggestion: Candidate? { refusal == nil ? ranked.first : nil }
    }

    struct Summary: Encodable {
        var windows = 0, excluded = 0, candidates = 0, correct = 0, abstentions = 0
        var landmarkWindows = 0, expectedVisible = 0
        var ambiguous = 0, weakCoverage = 0, discontinuities = 0
        var precision, coverage, meanSignedLagMS: Double?
        var evaluationOnly = true

        mutating func record(_ sample: MouthSynchronization) {
            windows += 1
            if sample.window.exclude == true { excluded += 1; return }
            if !sample.tracks.isEmpty { landmarkWindows += 1 }
            if sample.window.target != nil { expectedVisible += 1 }
            let assessment = sample.assessment()
            if let picked = assessment.suggestion {
                candidates += 1
                let old = meanSignedLagMS ?? 0
                meanSignedLagMS = old + (Double(picked.lagMS) - old) / Double(candidates)
                if let target = sample.window.target, picked.box.contains(CGPoint(x: target.x, y: target.y)) { correct += 1 }
                precision = Double(correct) / Double(candidates)
            } else {
                abstentions += 1
                switch assessment.refusal {
                case .ambiguous: ambiguous += 1
                case .missingAudio, .missingVideo: weakCoverage += 1
                case .discontinuous: discontinuities += 1
                default: break
                }
            }
            coverage = Double(candidates) / Double(windows - excluded)
        }
    }

    private struct Track {
        var id: Int
        var offset: Int
        var firstBox: CGRect
        var lastTime: Double
        var interrupted = false
        var visibleBins = 0
    }

    let window: Window
    private var audio: [Double]
    private var audioBins = 0
    private var periodic = 0
    private var tracks: [Track] = []
    private var binTotals: [Double] = []
    private var binCounts: [Int32] = []
    private var idToSlot = SIMD64<Int8>(repeating: -1)
    private var interrupted = false
    private var lastTime: Double?
    private var epoch: UInt64?

    init(window: Window, audio points: ArraySlice<VoicePoint>) throws {
        guard window.start.isFinite, window.start >= 0, (2...12).contains(window.end - window.start) else {
            throw SpeechIntervals.Failure.invalid
        }
        if let target = window.target {
            guard (0...1).contains(target.x), (0...1).contains(target.y) else { throw SpeechIntervals.Failure.invalid }
        }
        self.window = window
        let n = Int(((window.end - window.start) * 10 + 0.000001).rounded(.down))
        var activity = [Double](repeating: .nan, count: n)
        var available = 0
        var previous: VoicePoint?
        let minTime = window.start + 0.1 - 1e-6
        let maxTime = window.end + 1e-6
        for p in points where p.time >= minTime && p.time <= maxTime {
            if let previous, !p.follows(previous) { interrupted = true }
            previous = p
            guard p.flags.intersection([.invalid, .clipped]).isEmpty else { continue }
            let i = Int(floor((p.time - window.start - 0.05) * 10))
            guard i >= 0 && i < n && activity[i].isNaN else { continue }
            if p.flags.contains(.digitalSilence) {
                activity[i] = 0
                available += 1
            } else if p.flags.isEmpty, let db = p.levelDB, db.isFinite {
                activity[i] = min(1, max(0, (db + 52) / 35))
                available += 1
                if p.usablePitch != nil { periodic += 1 }
            }
        }
        audio = activity
        audioBins = available
    }

    mutating func clear() {
        tracks.removeAll(keepingCapacity: false)
        binTotals.removeAll(keepingCapacity: false)
        binCounts.removeAll(keepingCapacity: false)
        idToSlot = SIMD64<Int8>(repeating: -1)
        audio = []
        audioBins = 0
        interrupted = true
    }

    /// Only these numbers are retained while waiting for live speech to finalize.
    struct Snapshot: Sendable {
        struct Mouth: Sendable {
            let id: Int
            let box: CGRect
            let gap: Double?
        }
        let time: Double
        let sourceEpoch: UInt64?
        let faces: [Mouth]

        init(_ frame: AnalysisFrame) {
            time = frame.time
            sourceEpoch = frame.sourceEpoch
            faces = frame.faces.map { face in
                let usable = face.hasLandmarks && (0.5...1).contains(face.quality) && !face.box.isEmpty
                return Mouth(id: face.id, box: face.box, gap: usable ? face.dynamics?.lipGap : nil)
            }
        }
        func uniqueBox(for id: Int) -> CGRect? {
            guard let hit = faces.firstIndex(where: { $0.id == id }) else { return nil }
            let box = faces[hit].box
            guard !box.isEmpty else { return nil }
            for index in faces.indices where index != hit {
                let other = faces[index]
                if other.id == id || MouthSynchronization.overlapsAtLeastQuarter(other.box, box) { return nil }
            }
            return box
        }
    }

    @inline(__always)
    static func overlapsAtLeastQuarter(_ a: CGRect, _ b: CGRect) -> Bool {
        if a.size.width > 0 && a.size.height > 0 && b.size.width > 0 && b.size.height > 0 {
            let x0 = max(a.origin.x, b.origin.x)
            let x1 = min(a.origin.x + a.size.width, b.origin.x + b.size.width)
            if x1 <= x0 { return false }
            let y0 = max(a.origin.y, b.origin.y)
            let y1 = min(a.origin.y + a.size.height, b.origin.y + b.size.height)
            if y1 <= y0 { return false }
            let inter = (x1 - x0) * (y1 - y0)
            return inter / (a.size.width * a.size.height + b.size.width * b.size.height - inter) >= 0.25
        }
        return FocusedAnalysis.overlap(a, b) >= 0.25
    }

    @inline(__always)
    private static func rectsIntersect(_ a: CGRect, _ b: CGRect) -> Bool {
        if a.size.width > 0 && a.size.height > 0 && b.size.width > 0 && b.size.height > 0 {
            return a.origin.x < b.origin.x + b.size.width &&
                   b.origin.x < a.origin.x + a.size.width &&
                   a.origin.y < b.origin.y + b.size.height &&
                   b.origin.y < a.origin.y + a.size.height
        }
        return a.intersects(b)
    }

    @inline(__always)
    private mutating func beginObserve(time: Double, sourceEpoch: UInt64?, cut: Bool, faceCount: Int) -> Int? {
        guard time >= window.start, time < window.end, !interrupted else { return nil }
        if cut && time > window.start + 0.001 { interrupted = true; return nil }
        if let lastTime, time <= lastTime || sourceEpoch != epoch {
            interrupted = true
            return nil
        }
        lastTime = time
        epoch = sourceEpoch
        let bin = Int(floor((time - window.start) * 10 + 1e-6))
        guard bin >= 0 && bin < audio.count else { return nil }
        if tracks.isEmpty && faceCount > 0 {
            let cap = min(32, faceCount)
            tracks.reserveCapacity(cap)
            binTotals.reserveCapacity(cap * audio.count)
            binCounts.reserveCapacity(cap * audio.count)
        }
        return bin
    }

    @inline(__always)
    private mutating func appendNewTrack(id: Int, box: CGRect, gap: Double, time: Double, bin: Int, binCount: Int) -> Int {
        guard tracks.count < 32 else { interrupted = true; return -1 }
        let newSlot = tracks.count
        let offset = newSlot &* binCount
        binTotals.append(contentsOf: repeatElement(0.0, count: binCount))
        binCounts.append(contentsOf: repeatElement(Int32(0), count: binCount))
        binTotals[offset &+ bin] = gap
        binCounts[offset &+ bin] = 1
        tracks.append(Track(id: id, offset: offset, firstBox: box, lastTime: time, interrupted: false, visibleBins: 1))
        if id <= 64 { idToSlot[id &- 1] = Int8(newSlot) }
        return newSlot
    }

    @inline(__always)
    private mutating func recordFace(id: Int, box: CGRect, gap: Double, time: Double, bin: Int, binCount: Int, hintSlot: Int) -> Bool {
        let slot: Int
        if hintSlot < tracks.count && tracks[hintSlot].id == id {
            slot = hintSlot
        } else if id <= 64 {
            slot = Int(idToSlot[id &- 1])
        } else {
            var found = -1
            for i in 0..<tracks.count where tracks[i].id == id { found = i; break }
            slot = found
        }
        if slot >= 0 {
            if !Self.rectsIntersect(tracks[slot].firstBox, box) || time - tracks[slot].lastTime > 0.25 {
                tracks[slot].interrupted = true
            }
            tracks[slot].lastTime = time
            let idx = tracks[slot].offset &+ bin
            if binCounts[idx] == 0 { tracks[slot].visibleBins &+= 1 }
            binTotals[idx] += gap
            binCounts[idx] &+= 1
            return true
        }
        return appendNewTrack(id: id, box: box, gap: gap, time: time, bin: bin, binCount: binCount) >= 0
    }

    /// Fused single-pass observation + coverage validation for `ReactionAttribution`,
    /// eliminating duplicate face loops and per-face CoW/bounds checks.
    mutating func observeValidatedTurn(frames: [AnalysisFrame], start: Double, end: Double,
                                       epoch expectedEpoch: UInt64) -> (firstIdx: Int, lastIdx: Int)? {
        struct Coverage {
            var id: Int
            var seen: Int
            var usable: Int
            var trackSlot: Int32
        }
        let binCount = audio.count
        var previous = start
        var count = 0
        var firstIdx = -1
        var lastIdx = -1
        var entries: [Coverage] = []
        var covSlot = SIMD64<Int8>(repeating: -1)
        var pendingNew = false

        // Use unsafe buffer pointers to borrow AnalysisFrame and FaceSample fields directly
        // without copying structs or triggering ARC retains/releases on landmark arrays.
        let okAll = frames.withUnsafeBufferPointer { framesBuf -> Bool in
            let frameCount = framesBuf.count
            guard let framesPtr = framesBuf.baseAddress else { return end - previous <= 0.25 }
            for i in 0..<frameCount {
                let time = framesPtr[i].time
                guard time >= start && time < end else { continue }
                guard framesPtr[i].sourceEpoch == expectedEpoch, time - previous <= 0.25,
                      count == 0 || time > previous else { return false }
                let faceCount = framesPtr[i].faces.count
                if firstIdx < 0 {
                    firstIdx = i
                    entries.reserveCapacity(min(32, faceCount))
                    let cap = min(32, faceCount)
                    if tracks.isEmpty && cap > 0 {
                        tracks.reserveCapacity(cap)
                        binTotals.reserveCapacity(cap * binCount)
                        binCounts.reserveCapacity(cap * binCount)
                    }
                } else if faceCount != entries.count {
                    // Every frame in a valid turn must observe the exact same set of IDs with no duplicates.
                    return false
                }
                lastIdx = i
                previous = time
                count &+= 1
                lastTime = time
                epoch = expectedEpoch

                let bin = Int(floor((time - window.start) * 10 + 1e-6))
                let validBin = (bin >= 0 && bin < binCount)

                if count > 1 && !pendingNew && validBin && !tracks.isEmpty {
                    // Steady-state fast path: all tracks already allocated; zero ARC/CoW/bounds checks across all faces.
                    var ok = true
                    entries.withUnsafeMutableBufferPointer { eBuf in
                        tracks.withUnsafeMutableBufferPointer { trBuf in
                            binTotals.withUnsafeMutableBufferPointer { totBuf in
                                binCounts.withUnsafeMutableBufferPointer { cntBuf in
                                    framesPtr[i].faces.withUnsafeBufferPointer { fBuf in
                                        let ePtr = eBuf.baseAddress!
                                        let eCount = eBuf.count
                                        let trPtr = trBuf.baseAddress!
                                        let totPtr = totBuf.baseAddress!
                                        let cntPtr = cntBuf.baseAddress!
                                        let fPtr = fBuf.baseAddress!
                                        for fIdx in 0..<faceCount {
                                            let id = fPtr[fIdx].id
                                            guard id > 0 else { ok = false; return }
                                            let cSlot: Int
                                            if ePtr[fIdx].id == id {
                                                cSlot = fIdx
                                            } else if id <= 64 {
                                                cSlot = Int(covSlot[id &- 1])
                                            } else {
                                                var found = -1
                                                for k in 0..<eCount where ePtr[k].id == id { found = k; break }
                                                cSlot = found
                                            }
                                            guard cSlot >= 0, ePtr[cSlot].seen != count else { ok = false; return }
                                            ePtr[cSlot].seen = count
                                            let q = fPtr[fIdx].quality
                                            if fPtr[fIdx].hasLandmarks, q >= 0.5, q <= 1.0,
                                               let gap = fPtr[fIdx].dynamics?.lipGap,
                                               gap >= 0, gap <= 100 {
                                                let box = fPtr[fIdx].box
                                                if !box.isEmpty {
                                                    ePtr[cSlot].usable &+= 1
                                                    let tSlot = Int(ePtr[cSlot].trackSlot)
                                                    if tSlot >= 0 {
                                                        if !Self.rectsIntersect(trPtr[tSlot].firstBox, box) ||
                                                            time - trPtr[tSlot].lastTime > 0.25 {
                                                            trPtr[tSlot].interrupted = true
                                                        }
                                                        trPtr[tSlot].lastTime = time
                                                        let idx = trPtr[tSlot].offset &+ bin
                                                        if cntPtr[idx] == 0 { trPtr[tSlot].visibleBins &+= 1 }
                                                        totPtr[idx] += gap
                                                        cntPtr[idx] &+= 1
                                                    } else {
                                                        pendingNew = true
                                                        ok = false
                                                        return
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if ok { continue }
                    return false
                }

                // General path (frame 1, or while any face has `trackSlot == -1` waiting for first usable lipGap).
                pendingNew = false
                let generalOK = framesPtr[i].faces.withUnsafeBufferPointer { fBuf -> Bool in
                    guard let fPtr = fBuf.baseAddress else { return true }
                    for fIdx in 0..<faceCount {
                        let id = fPtr[fIdx].id
                        guard id > 0 else { return false }
                        let cSlot: Int
                        if fIdx < entries.count && entries[fIdx].id == id {
                            cSlot = fIdx
                        } else if id <= 64 {
                            cSlot = Int(covSlot[id &- 1])
                        } else {
                            var found = -1
                            for k in 0..<entries.count where entries[k].id == id { found = k; break }
                            cSlot = found
                        }
                        let box = fPtr[fIdx].box
                        let q = fPtr[fIdx].quality
                        let gapOpt: Double?
                        if fPtr[fIdx].hasLandmarks, q >= 0.5, q <= 1.0, !box.isEmpty,
                           let g = fPtr[fIdx].dynamics?.lipGap, g >= 0, g <= 100 {
                            gapOpt = g
                        } else {
                            gapOpt = nil
                        }
                        let usable = gapOpt != nil
                        let slotIndex: Int
                        if cSlot >= 0 {
                            guard entries[cSlot].seen != count else { return false }
                            entries[cSlot].seen = count
                            if usable { entries[cSlot].usable &+= 1 }
                            slotIndex = cSlot
                        } else {
                            guard count == 1 else { return false }
                            slotIndex = entries.count
                            entries.append(Coverage(id: id, seen: 1, usable: usable ? 1 : 0, trackSlot: -1))
                            if id <= 64 && slotIndex < 127 { covSlot[id &- 1] = Int8(slotIndex) }
                        }
                        if validBin, let gap = gapOpt {
                            let tSlot = Int(entries[slotIndex].trackSlot)
                            if tSlot >= 0 {
                                if !Self.rectsIntersect(tracks[tSlot].firstBox, box) ||
                                    time - tracks[tSlot].lastTime > 0.25 {
                                    tracks[tSlot].interrupted = true
                                }
                                tracks[tSlot].lastTime = time
                                let idx = tracks[tSlot].offset &+ bin
                                if binCounts[idx] == 0 { tracks[tSlot].visibleBins &+= 1 }
                                binTotals[idx] += gap
                                binCounts[idx] &+= 1
                            } else {
                                let newSlot = appendNewTrack(id: id, box: box, gap: gap,
                                                             time: time, bin: bin, binCount: binCount)
                                guard newSlot >= 0 else { return false }
                                entries[slotIndex].trackSlot = Int32(newSlot)
                            }
                        } else if entries[slotIndex].trackSlot < 0 {
                            pendingNew = true
                        }
                    }
                    return true
                }
                if !generalOK { return false }
            }
            return end - previous <= 0.25
        }
        guard okAll else { return nil }
        let minUsable = count * 4
        for e in entries {
            if e.seen != count || e.usable * 5 < minUsable { return nil }
        }
        return (firstIdx, lastIdx)
    }

    /// Fused single-pass observation + coverage validation for `Snapshot` arrays.
    mutating func observeValidatedTurn(samples frames: [Snapshot], start: Double, end: Double,
                                       epoch expectedEpoch: UInt64) -> (firstIdx: Int, lastIdx: Int)? {
        struct Coverage {
            var id: Int
            var seen: Int
            var usable: Int
            var trackSlot: Int32
        }
        let binCount = audio.count
        var previous = start
        var count = 0
        var firstIdx = -1
        var lastIdx = -1
        var entries: [Coverage] = []
        var covSlot = SIMD64<Int8>(repeating: -1)
        var pendingNew = false

        for i in 0..<frames.count {
            let frame = frames[i]
            let time = frame.time
            guard time >= start && time < end else { continue }
            guard frame.sourceEpoch == expectedEpoch, time - previous <= 0.25,
                  count == 0 || time > previous else { return nil }
            let faces = frame.faces
            let faceCount = faces.count
            if firstIdx < 0 {
                firstIdx = i
                entries.reserveCapacity(min(32, faceCount))
                let cap = min(32, faceCount)
                if tracks.isEmpty && cap > 0 {
                    tracks.reserveCapacity(cap)
                    binTotals.reserveCapacity(cap * binCount)
                    binCounts.reserveCapacity(cap * binCount)
                }
            } else if faceCount != entries.count {
                return nil
            }
            lastIdx = i
            previous = time
            count &+= 1
            lastTime = time
            epoch = expectedEpoch

            let bin = Int(floor((time - window.start) * 10 + 1e-6))
            let validBin = (bin >= 0 && bin < binCount)

            if count > 1 && !pendingNew && validBin && !tracks.isEmpty {
                var ok = true
                entries.withUnsafeMutableBufferPointer { eBuf in
                    tracks.withUnsafeMutableBufferPointer { trBuf in
                        binTotals.withUnsafeMutableBufferPointer { totBuf in
                            binCounts.withUnsafeMutableBufferPointer { cntBuf in
                                faces.withUnsafeBufferPointer { fBuf in
                                    let ePtr = eBuf.baseAddress!
                                    let eCount = eBuf.count
                                    let trPtr = trBuf.baseAddress!
                                    let totPtr = totBuf.baseAddress!
                                    let cntPtr = cntBuf.baseAddress!
                                    let fPtr = fBuf.baseAddress!
                                    for fIdx in 0..<faceCount {
                                        let face = fPtr[fIdx]
                                        let id = face.id
                                        guard id > 0 else { ok = false; return }
                                        let cSlot: Int
                                        if ePtr[fIdx].id == id {
                                            cSlot = fIdx
                                        } else if id <= 64 {
                                            cSlot = Int(covSlot[id &- 1])
                                        } else {
                                            var found = -1
                                            for k in 0..<eCount where ePtr[k].id == id { found = k; break }
                                            cSlot = found
                                        }
                                        guard cSlot >= 0, ePtr[cSlot].seen != count else { ok = false; return }
                                        ePtr[cSlot].seen = count
                                        if let gap = face.gap, gap >= 0, gap <= 100 {
                                            ePtr[cSlot].usable &+= 1
                                            let tSlot = Int(ePtr[cSlot].trackSlot)
                                            if tSlot >= 0 {
                                                if !Self.rectsIntersect(trPtr[tSlot].firstBox, face.box) ||
                                                    time - trPtr[tSlot].lastTime > 0.25 {
                                                    trPtr[tSlot].interrupted = true
                                                }
                                                trPtr[tSlot].lastTime = time
                                                let idx = trPtr[tSlot].offset &+ bin
                                                if cntPtr[idx] == 0 { trPtr[tSlot].visibleBins &+= 1 }
                                                totPtr[idx] += gap
                                                cntPtr[idx] &+= 1
                                            } else {
                                                ok = false
                                                return
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if ok { continue }
                return nil
            }

            pendingNew = false
            for fIdx in 0..<faceCount {
                let face = faces[fIdx]
                let id = face.id
                guard id > 0 else { return nil }
                let cSlot: Int
                if fIdx < entries.count && entries[fIdx].id == id {
                    cSlot = fIdx
                } else if id <= 64 {
                    cSlot = Int(covSlot[id &- 1])
                } else {
                    var found = -1
                    for k in 0..<entries.count where entries[k].id == id { found = k; break }
                    cSlot = found
                }
                let usable = face.gap.map { $0 >= 0 && $0 <= 100 } ?? false
                let slotIndex: Int
                if cSlot >= 0 {
                    guard entries[cSlot].seen != count else { return nil }
                    entries[cSlot].seen = count
                    if usable { entries[cSlot].usable &+= 1 }
                    slotIndex = cSlot
                } else {
                    guard count == 1 else { return nil }
                    slotIndex = entries.count
                    entries.append(Coverage(id: id, seen: 1, usable: usable ? 1 : 0, trackSlot: -1))
                    if id <= 64 && slotIndex < 127 { covSlot[id &- 1] = Int8(slotIndex) }
                }
                if validBin && usable, let gap = face.gap {
                    let tSlot = Int(entries[slotIndex].trackSlot)
                    if tSlot >= 0 {
                        if !Self.rectsIntersect(tracks[tSlot].firstBox, face.box) ||
                            time - tracks[tSlot].lastTime > 0.25 {
                            tracks[tSlot].interrupted = true
                        }
                        tracks[tSlot].lastTime = time
                        let idx = tracks[tSlot].offset &+ bin
                        if binCounts[idx] == 0 { tracks[tSlot].visibleBins &+= 1 }
                        binTotals[idx] += gap
                        binCounts[idx] &+= 1
                    } else {
                        let newSlot = appendNewTrack(id: id, box: face.box, gap: gap,
                                                     time: time, bin: bin, binCount: binCount)
                        guard newSlot >= 0 else { return nil }
                        entries[slotIndex].trackSlot = Int32(newSlot)
                    }
                } else if entries[slotIndex].trackSlot < 0 {
                    pendingNew = true
                }
            }
        }
        guard end - previous <= 0.25 else { return nil }
        let minUsable = count * 4
        for e in entries {
            if e.seen != count || e.usable * 5 < minUsable { return nil }
        }
        return (firstIdx, lastIdx)
    }

    mutating func observe(_ frame: AnalysisFrame, cut: Bool) {
        guard let bin = beginObserve(time: frame.time, sourceEpoch: frame.sourceEpoch,
                                     cut: cut, faceCount: frame.faces.count) else { return }
        let binCount = audio.count
        let time = frame.time
        var seen: UInt64 = 0
        var otherIDs: Set<Int>?
        frame.faces.withUnsafeBufferPointer { fBuf in
            guard let fPtr = fBuf.baseAddress else { return }
            for fIdx in 0..<fBuf.count {
                let id = fPtr[fIdx].id
                guard id > 0 else { interrupted = true; return }
                if id <= 64 {
                    let bit = UInt64(1) &<< (id &- 1)
                    guard seen & bit == 0 else { interrupted = true; return }
                    seen |= bit
                } else {
                    if otherIDs == nil { otherIDs = [] }
                    if !otherIDs!.insert(id).inserted { interrupted = true; return }
                }
                let q = fPtr[fIdx].quality
                guard fPtr[fIdx].hasLandmarks, q >= 0.5, q <= 1.0,
                      let gap = fPtr[fIdx].dynamics?.lipGap,
                      gap >= 0, gap <= 100 else { continue }
                let box = fPtr[fIdx].box
                guard !box.isEmpty else { continue }
                guard recordFace(id: id, box: box, gap: gap, time: time, bin: bin, binCount: binCount, hintSlot: fIdx) else { return }
            }
        }
    }

    mutating func observe(_ frame: Snapshot, cut: Bool) {
        guard let bin = beginObserve(time: frame.time, sourceEpoch: frame.sourceEpoch,
                                     cut: cut, faceCount: frame.faces.count) else { return }
        let binCount = audio.count
        let time = frame.time
        var seen: UInt64 = 0
        var otherIDs: Set<Int>?
        for fIdx in 0..<frame.faces.count {
            let face = frame.faces[fIdx]
            let id = face.id
            guard id > 0 else { interrupted = true; return }
            if id <= 64 {
                let bit = UInt64(1) &<< (id &- 1)
                guard seen & bit == 0 else { interrupted = true; return }
                seen |= bit
            } else {
                if otherIDs == nil { otherIDs = [] }
                if !otherIDs!.insert(id).inserted { interrupted = true; return }
            }
            guard let gap = face.gap, gap >= 0, gap <= 100 else { continue }
            guard recordFace(id: id, box: face.box, gap: gap, time: time, bin: bin, binCount: binCount, hintSlot: fIdx) else { return }
        }
    }

    @inline(__always)
    private static func correlationCentered(_ xPtr: UnsafePointer<Double>, _ yPtr: UnsafePointer<Double>,
                                            count: Int, sumX: Double, sumY: Double) -> Double? {
        guard count >= 7 else { return nil }
        let n = Double(count)
        let a = sumX / n
        let b = sumY / n
        let va = SIMD4<Double>(repeating: a)
        let vb = SIMD4<Double>(repeating: b)
        var vxy = SIMD4<Double>.zero
        var vxx = SIMD4<Double>.zero
        var vyy = SIMD4<Double>.zero
        var i = 0
        let vecEnd = count &- 3
        while i < vecEnd {
            let dx = SIMD4<Double>(xPtr[i], xPtr[i &+ 1], xPtr[i &+ 2], xPtr[i &+ 3]) - va
            let dy = SIMD4<Double>(yPtr[i], yPtr[i &+ 1], yPtr[i &+ 2], yPtr[i &+ 3]) - vb
            vxy.addProduct(dx, dy)
            vxx.addProduct(dx, dx)
            vyy.addProduct(dy, dy)
            i &+= 4
        }
        var xy = vxy[0] + vxy[1] + vxy[2] + vxy[3]
        var xx = vxx[0] + vxx[1] + vxx[2] + vxx[3]
        var yy = vyy[0] + vyy[1] + vyy[2] + vyy[3]
        while i < count {
            let dx = xPtr[i] - a
            let dy = yPtr[i] - b
            xy += dx * dy
            xx += dx * dx
            yy += dy * dy
            i &+= 1
        }
        // Suppress still photos, low dynamic range and constant audio.
        guard xx / n >= 0.01, yy / n >= 1 else { return nil }
        return xy / sqrt(xx * yy)
    }

    @inline(__always)
    private static func sumSlice(_ ptr: UnsafePointer<Double>, count: Int) -> Double {
        var s = 0.0
        for i in 0..<count { s += ptr[i] }
        return s
    }

    /// Return only per-window evidence. The labelled target point is never
    /// consulted until Summary scores an independently selected candidate.
    func assessment() -> Assessment {
        let binCount = audio.count
        let available = audioBins
        var visible = 0
        for track in tracks where !track.interrupted {
            if track.visibleBins > visible { visible = track.visibleBins }
        }
        var ranked: [Candidate] = []
        func report(_ reason: Assessment.Refusal?) -> Assessment {
            Assessment(expectedBins: binCount, audioBins: available, mouthBins: visible,
                       pitchedBins: periodic, ranked: ranked, refusal: reason)
        }
        guard window.exclude != true else { return report(.excluded) }
        guard !interrupted else { return report(.discontinuous) }
        // Require at least 80% coverage, rounded up to a whole number of bins.
        let minPairs = (binCount * 4 + 4) / 5
        guard available >= minPairs else { return report(.missingAudio) }
        guard periodic >= 6 else { return report(.quiet) }
        guard visible >= minPairs else { return report(.missingVideo) }

        let allAudioValid = (available == binCount)
        let scratchCount = binCount * 3 + (binCount + 1) * 2
        withUnsafeTemporaryAllocation(of: Double.self, capacity: scratchCount) { scratch in
            let base = scratch.baseAddress!
            let means = base
            let xs = base.advanced(by: binCount)
            let ys = base.advanced(by: binCount * 2)
            let audioPrefix = base.advanced(by: binCount * 3)
            let meansPrefix = base.advanced(by: binCount * 3 + binCount + 1)

            audio.withUnsafeBufferPointer { aBuf in
                binTotals.withUnsafeBufferPointer { tBuf in
                    binCounts.withUnsafeBufferPointer { cBuf in
                        guard let aPtr = aBuf.baseAddress, let tPtr = tBuf.baseAddress, let cPtr = cBuf.baseAddress else { return }
                        if allAudioValid {
                            var acc = 0.0
                            audioPrefix[0] = 0.0
                            for i in 0..<binCount {
                                acc += aPtr[i]
                                audioPrefix[i &+ 1] = acc
                            }
                        }

                        for track in tracks where !track.interrupted && track.visibleBins >= minPairs {
                            let off = track.offset
                            let denseTrack = allAudioValid && track.visibleBins == binCount
                            if denseTrack {
                                var acc = 0.0
                                meansPrefix[0] = 0.0
                                for i in 0..<binCount {
                                    let m = tPtr[off &+ i] / Double(cPtr[off &+ i])
                                    means[i] = m
                                    acc += m
                                    meansPrefix[i &+ 1] = acc
                                }
                            } else {
                                for i in 0..<binCount {
                                    let cnt = cPtr[off &+ i]
                                    means[i] = cnt > 0 ? tPtr[off &+ i] / Double(cnt) : .nan
                                }
                            }

                            var best = -1.0, delay = 0, paired = 0
                            for lag in -3...3 {
                                let start = lag < 0 ? -lag : 0
                                let end = lag > 0 ? binCount &- lag : binCount
                                let span = end &- start
                                guard span >= minPairs else { continue }

                                if denseTrack {
                                    let xStart = aPtr.advanced(by: start)
                                    let yStart = means.advanced(by: start &+ lag)
                                    let sx = audioPrefix[end] - audioPrefix[start]
                                    let sy = meansPrefix[end &+ lag] - meansPrefix[start &+ lag]
                                    guard let score = Self.correlationCentered(xStart, yStart, count: span, sumX: sx, sumY: sy),
                                          score > best else { continue }
                                    let half = span >> 1
                                    let sxE = audioPrefix[start &+ half] - audioPrefix[start]
                                    let syE = meansPrefix[start &+ lag &+ half] - meansPrefix[start &+ lag]
                                    guard let early = Self.correlationCentered(xStart, yStart, count: half, sumX: sxE, sumY: syE),
                                          early >= 0.45 else { continue }
                                    let lateOff = span &- half
                                    let sxL = audioPrefix[end] - audioPrefix[start &+ lateOff]
                                    let syL = meansPrefix[end &+ lag] - meansPrefix[start &+ lag &+ lateOff]
                                    guard let late = Self.correlationCentered(xStart.advanced(by: lateOff),
                                                                              yStart.advanced(by: lateOff),
                                                                              count: half, sumX: sxL, sumY: syL),
                                          late >= 0.45 else { continue }
                                    best = score
                                    delay = lag * 100
                                    paired = span
                                } else {
                                    var pairCount = 0
                                    var sx = 0.0, sy = 0.0
                                    for i in start..<end {
                                        let x = aPtr[i]
                                        let y = means[i &+ lag]
                                        if !x.isNaN && !y.isNaN {
                                            xs[pairCount] = x
                                            ys[pairCount] = y
                                            sx += x
                                            sy += y
                                            pairCount &+= 1
                                        }
                                    }
                                    guard pairCount >= minPairs,
                                          let score = Self.correlationCentered(xs, ys, count: pairCount, sumX: sx, sumY: sy),
                                          score > best else { continue }
                                    let half = pairCount >> 1
                                    let sxE = Self.sumSlice(xs, count: half)
                                    let syE = Self.sumSlice(ys, count: half)
                                    guard let early = Self.correlationCentered(xs, ys, count: half, sumX: sxE, sumY: syE),
                                          early >= 0.45 else { continue }
                                    let lateOff = pairCount &- half
                                    let sxL = Self.sumSlice(xs.advanced(by: lateOff), count: half)
                                    let syL = Self.sumSlice(ys.advanced(by: lateOff), count: half)
                                    guard let late = Self.correlationCentered(xs.advanced(by: lateOff),
                                                                              ys.advanced(by: lateOff),
                                                                              count: half, sumX: sxL, sumY: syL),
                                          late >= 0.45 else { continue }
                                    best = score
                                    delay = lag * 100
                                    paired = pairCount
                                }
                            }
                            if best > 0 {
                                ranked.append(Candidate(track: track.id, box: track.firstBox, lagMS: delay,
                                                        score: best, pairedBins: paired))
                            }
                        }
                    }
                }
            }
        }
        ranked.sort { $0.score == $1.score ? $0.track < $1.track : $0.score > $1.score }
        guard let first = ranked.first, first.score >= 0.7 else { return report(.weak) }
        guard ranked.count == 1 || first.score - ranked[1].score >= 0.15 else { return report(.ambiguous) }
        return report(nil)
    }

    func result() -> Outcome {
        guard let first = assessment().suggestion else { return .unknown }
        return .candidate(box: first.box, lagMS: first.lagMS)
    }
}
