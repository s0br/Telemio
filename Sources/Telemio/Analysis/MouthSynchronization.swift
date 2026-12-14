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

    private struct Bin {
        var total = 0.0
        var count = 0
        var mean: Double? { count > 0 ? total / Double(count) : nil }
    }

    private struct Track {
        var bins: [Bin]
        var firstBox: CGRect
        var lastTime: Double
        var interrupted = false
        var visibleBins = 0
    }

    let window: Window
    private var audio: [Double?]
    private var periodic = 0
    private var tracks: [Int: Track] = [:]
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
        var activity = [Double?](repeating: nil, count: n)
        var previous: VoicePoint?
        for p in points where p.time >= window.start + 0.1 - 1e-6 && p.time <= window.end + 1e-6 {
            if let previous, !p.follows(previous) { interrupted = true }
            previous = p
            guard p.flags.intersection([.invalid, .clipped]).isEmpty else { continue }
            let i = Int(floor((p.time - window.start - 0.05) * 10))
            guard activity.indices.contains(i), activity[i] == nil else { continue }
            if p.flags.contains(.digitalSilence) { activity[i] = 0 }
            else if p.flags.isEmpty, let db = p.levelDB, db.isFinite {
                activity[i] = min(1, max(0, (db + 52) / 35))
                if p.usablePitch != nil { periodic += 1 }
            }
        }
        audio = activity
    }

    mutating func clear() { tracks = [:]; audio = []; interrupted = true }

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
                if other.id == id || FocusedAnalysis.overlap(other.box, box) >= 0.25 { return nil }
            }
            return box
        }
    }

    mutating func observe(_ frame: AnalysisFrame, cut: Bool) {
        observe(Snapshot(frame), cut: cut)
    }

    mutating func observe(_ frame: Snapshot, cut: Bool) {
        guard frame.time >= window.start, frame.time < window.end, !interrupted else { return }
        if cut && frame.time > window.start + 0.001 { interrupted = true; return }
        if let lastTime, frame.time <= lastTime || frame.sourceEpoch != epoch {
            interrupted = true
            return
        }
        lastTime = frame.time
        epoch = frame.sourceEpoch
        let bin = Int(floor((frame.time - window.start) * 10 + 1e-6))
        guard audio.indices.contains(bin) else { return }
        let binCount = audio.count
        let time = frame.time
        func update(_ track: inout Track, box: CGRect, gap: Double) {
            if !track.firstBox.intersects(box) || time - track.lastTime > 0.25 {
                track.interrupted = true
            }
            track.lastTime = time
            if track.bins[bin].count == 0 { track.visibleBins += 1 }
            track.bins[bin].total += gap
            track.bins[bin].count += 1
        }

        // Track IDs need not be dense. Most frames use the first 64 IDs.
        var seen: UInt64 = 0
        var otherIDs = Set<Int>()
        for face in frame.faces {
            guard face.id > 0 else { interrupted = true; return }
            if face.id <= 64 {
                let bit = UInt64(1) << (face.id - 1)
                guard seen & bit == 0 else { interrupted = true; return }
                seen |= bit
            } else if !otherIDs.insert(face.id).inserted {
                interrupted = true
                return
            }
            guard let gap = face.gap, (0...100).contains(gap) else { continue }
            if let index = tracks.index(forKey: face.id) {
                update(&tracks.values[index], box: face.box, gap: gap)
            } else {
                guard tracks.count < 32 else { interrupted = true; return }
                var track = Track(bins: Array(repeating: Bin(), count: binCount),
                                  firstBox: face.box, lastTime: time)
                update(&track, box: face.box, gap: gap)
                tracks[face.id] = track
            }
        }
    }

    private func correlation(_ pairs: ArraySlice<(Double, Double)>) -> Double? {
        guard pairs.count >= 7 else { return nil }
        let n = Double(pairs.count)
        let a = pairs.reduce(0) { $0 + $1.0 } / n
        let b = pairs.reduce(0) { $0 + $1.1 } / n
        var xy = 0.0, xx = 0.0, yy = 0.0
        for (x, y) in pairs {
            xy += (x - a) * (y - b)
            xx += (x - a) * (x - a)
            yy += (y - b) * (y - b)
        }
        // Suppress still photos, low dynamic range and constant audio.
        guard xx / n >= 0.01, yy / n >= 1 else { return nil }
        return xy / sqrt(xx * yy)
    }

    /// Return only per-window evidence. The labelled target point is never
    /// consulted until Summary scores an independently selected candidate.
    func assessment() -> Assessment {
        let binCount = audio.count
        var available = 0
        for sample in audio where sample != nil {
            available += 1
        }
        let visible = tracks.values.lazy.filter { !$0.interrupted }.map { $0.visibleBins }.max() ?? 0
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

        var means = [Double?](repeating: nil, count: binCount)
        var pairs = [(Double, Double)]()
        pairs.reserveCapacity(binCount)
        for (id, track) in tracks where !track.interrupted && track.visibleBins >= minPairs {
            for i in means.indices { means[i] = track.bins[i].mean }
            var best = -1.0, delay = 0, paired = 0
            for lag in -3...3 {
                let start = max(0, -lag)
                let end = min(binCount, binCount - lag)
                guard end - start >= minPairs else { continue }
                pairs.removeAll(keepingCapacity: true)
                for i in start..<end {
                    if let x = audio[i], let y = means[i + lag] {
                        pairs.append((x, y))
                    }
                }
                guard pairs.count >= minPairs, let score = correlation(pairs[...]),
                      score > best else { continue }
                let half = pairs.count / 2
                guard let early = correlation(pairs.prefix(half)), early >= 0.45,
                      let late = correlation(pairs.suffix(half)), late >= 0.45 else { continue }
                best = score
                delay = lag * 100
                paired = pairs.count
            }
            if best > 0 {
                ranked.append(Candidate(track: id, box: track.firstBox, lagMS: delay,
                                        score: best, pairedBins: paired))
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
