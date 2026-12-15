import Foundation

/// A small local query language. Parsed filters are shown to the reviewer.
struct CorrelationQuery: Sendable, Equatable {
    typealias Kind = CorrelationEngine.Kind
    enum Direction: String, CaseIterable, Sendable, Codable {
        case around = "Either side", before = "Before", after = "After"
    }

    var seconds: Double
    var pitch: Double
    var level: Double
    var quiet: Double
    var direction: Direction
    var required: [Kind] = []
    var track: Int?
    var role: SearchRole?
    var audio: SearchAudio?
    var interval: ClosedRange<Double>?
    var simultaneous = false
    var phrase = ""
    var motion = ""
    var posture = ""
    var goal = ""
    var pitchSlope = 0
    var levelSlope = 0
    var reactionLabels: [ReactionLabel?] = []
    var reactionTopic: String?
    var reactionEvidence: ReactionEvidence?
    var unsupported: String?
    var ordered = false
    var strictDuration = false
    var strictPitch = false
    var strictLevel = false

    private static let quotedExtractRegex = try! NSRegularExpression(pattern: #"["“]([^"”]+)["”]"#)
    private static let quotedMaskRegex = try! NSRegularExpression(pattern: #"["“][^"”]+["”]"#)
    private static let quotePosRegex = try! NSRegularExpression(pattern: #"["“]"#)
    private static let lessThanRegex = try! NSRegularExpression(pattern: #"(?:<|≤|less than|shorter than|at most|under)\s*\d"#)
    private static let absoluteUnitRegex = try! NSRegularExpression(pattern: #"\d\s*(?:hz|dbfs)\b"#)
    private static let kindRegexes: [(Kind, NSRegularExpression)] = [
        (.motion, try! NSRegularExpression(pattern: #"\b(?:face|facial|eyes?|brows?|mouth|blinks?|nods?|pupil|lip|head|gaze|asymmetry)\b"#)),
        (.posture, try! NSRegularExpression(pattern: #"\b(?:posture|body|shoulders?|leans?|hands?|wrists?|fidget|gestures?)\b"#)),
        (.pitch, try! NSRegularExpression(pattern: #"\b(?:pitch|hz|f0)\b"#)),
        (.level, try! NSRegularExpression(pattern: #"\b(?:level|volume|louder|quieter|loudness|db)\b"#)),
        (.quiet, try! NSRegularExpression(pattern: #"\b(?:pause[ds]?|silence|quiet)\b"#)),
        (.gap, try! NSRegularExpression(pattern: #"\bgaps?\b"#)),
        (.caption, try! NSRegularExpression(pattern: #"\b(?:captions?|transcript)\b"#)),
        (.goal, try! NSRegularExpression(pattern: #"\b(?:goals?|milestones?|commitments?|proposals?|objections?)\b"#))
    ]
    private static let motionTermRegex = try! NSRegularExpression(pattern: #"\b(blink|nod|pupil|eye|mouth|lip|brow|head)s?\b"#)
    private static let postureTermRegex = try! NSRegularExpression(pattern: #"\b(lean|shoulder|hand|wrist|fidget)s?\b"#)
    private static let gazeTermRegex = try! NSRegularExpression(pattern: #"\bgaze\b"#)
    private static let goalTermRegex = try! NSRegularExpression(pattern: #"\b(commitment|proposal|objection)s?\b"#)
    private static let pitchRisingPre = try! NSRegularExpression(pattern: #"\b(?:higher|increas\w*|rise|rises|rising|up|louder|rose)\s+(?:in\s+)?(?:pitch|f0)\b"#)
    private static let pitchRisingPost = try! NSRegularExpression(pattern: #"\b(?:pitch|f0)\s+(?:went\s+)?(?:higher|increas\w*|rise|rises|rising|up|louder|rose)\b"#)
    private static let pitchFallingPre = try! NSRegularExpression(pattern: #"\b(?:lower|decreas\w*|drop\w*|down|quieter|fall\w*|fell)\s+(?:in\s+)?(?:pitch|f0)\b"#)
    private static let pitchFallingPost = try! NSRegularExpression(pattern: #"\b(?:pitch|f0)\s+(?:went\s+)?(?:lower|decreas\w*|drop\w*|down|quieter|fall\w*|fell)\b"#)
    private static let levelRisingPre = try! NSRegularExpression(pattern: #"\b(?:higher|increas\w*|rise|rises|rising|up|louder|rose)\s+(?:in\s+)?(?:level|volume|loudness)\b"#)
    private static let levelRisingPost = try! NSRegularExpression(pattern: #"\b(?:level|volume|loudness)\s+(?:went\s+)?(?:higher|increas\w*|rise|rises|rising|up|louder|rose)\b"#)
    private static let levelFallingPre = try! NSRegularExpression(pattern: #"\b(?:lower|decreas\w*|drop\w*|down|quieter|fall\w*|fell)\s+(?:in\s+)?(?:level|volume|loudness)\b"#)
    private static let levelFallingPost = try! NSRegularExpression(pattern: #"\b(?:level|volume|loudness)\s+(?:went\s+)?(?:lower|decreas\w*|drop\w*|down|quieter|fall\w*|fell)\b"#)
    private static let louderRegex = try! NSRegularExpression(pattern: #"\blouder\b"#)
    private static let quieterRegex = try! NSRegularExpression(pattern: #"\bquieter\b"#)
    private static let orderedRegex = try! NSRegularExpression(pattern: #"\b(then|followed by|subsequently|before|after)\b"#)
    private static let afterRegex = try! NSRegularExpression(pattern: #"\bafter\b"#)
    private static let withinRegex = try! NSRegularExpression(pattern: #"\bwithin\s+(\d+(?:\.\d+)?)\s*(?:s|sec|seconds?)\b"#)
    private static let numberWords = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
    private static let secondsRegex = try! NSRegularExpression(pattern: #"(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten)\s*(?:s|sec|seconds?)\b"#)
    private static let strictSecondsRegex = try! NSRegularExpression(pattern: #"(?:>(?!=)|more than|longer than|over)\s*(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten)\s*(?:s|sec|seconds?)\b"#)
    private static let percentRegex = try! NSRegularExpression(pattern: #"(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten)\s*%"#)
    private static let strictPercentRegex = try! NSRegularExpression(pattern: #"(?:>(?!=)|more than|longer than|over)\s*(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten)\s*%"#)
    private static let dbRegex = try! NSRegularExpression(pattern: #"(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten)\s*db\b"#)
    private static let strictDbRegex = try! NSRegularExpression(pattern: #"(?:>(?!=)|more than|longer than|over)\s*(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten)\s*db\b"#)

    init(_ raw: String = "", seconds: Double = 4, pitch: Double = 15, level: Double = 8,
         quiet: Double = 0.7, direction: Direction = .around,
         role: SearchRole? = nil, audio: SearchAudio? = nil) {
        self.role = role
        self.audio = audio
        self.seconds = min(30, max(0.1, seconds))
        self.pitch = max(5, pitch)
        self.level = max(3, level)
        self.quiet = max(0.2, quiet)
        self.direction = direction

        var text = String(raw.lowercased().prefix(360)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count <= 360 else { unsupported = "Shorten the query to 360 characters."; return }
        if text.isEmpty, role == nil && audio == nil { return }

        var nsText = text as NSString
        var fullRange = NSRange(location: 0, length: nsText.length)
        @inline(__always)
        func refreshNS() {
            nsText = text as NSString
            fullRange = NSRange(location: 0, length: nsText.length)
        }
        @inline(__always)
        func find(_ regex: NSRegularExpression) -> (Int, String)? {
            guard let m = regex.firstMatch(in: text, range: fullRange) else { return nil }
            return (m.range.location, nsText.substring(with: m.range(at: m.numberOfRanges - 1)))
        }
        @inline(__always)
        func has(_ regex: NSRegularExpression) -> Bool {
            regex.firstMatch(in: text, range: fullRange) != nil
        }

        if text.contains(where: { "\"“”".contains($0) }) {
            guard text.filter({ "\"“”".contains($0) }).count == 2,
                  let (_, quote) = find(Self.quotedExtractRegex),
                  !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                unsupported = "Use one complete quoted phrase."
                return
            }
            phrase = quote
            text = Self.quotedMaskRegex.stringByReplacingMatches(in: text, range: fullRange, withTemplate: " \" ")
            refreshNS()
        }
        let reactionSteps = reactionTerms(&text)
        guard unsupported == nil else { return }
        refreshNS()
        if has(Self.lessThanRegex) {
            unsupported = "Use a minimum threshold, such as pause > 2s."
        }
        if has(Self.absoluteUnitRegex) {
            unsupported = "Use changes such as pitch > 15% or level > 8 dB."
        }
        var parsed: [(Int, Kind)] = reactionSteps
        for (kind, regex) in Self.kindRegexes {
            if let m = regex.firstMatch(in: text, range: fullRange) {
                parsed.append((m.range.location, kind))
            }
        }
        if !phrase.isEmpty { parsed.append((find(Self.quotePosRegex)?.0 ?? 0, .caption)) }
        for (_, kind) in parsed.sorted(by: { $0.0 < $1.0 }) {
            if kind == .caption && phrase.isEmpty && parsed.contains(where: { $0.1 == .gap }) { continue }
            if kind == .reaction || !required.contains(kind) { required.append(kind) }
        }
        if let (_, value) = find(Self.motionTermRegex) {
            motion = value
        }
        if let (_, value) = find(Self.postureTermRegex) {
            posture = (value == "hand" || value == "fidget") ? "wrist" : value
        }
        if has(Self.gazeTermRegex) { motion = "pupil" }
        if let (_, value) = find(Self.goalTermRegex) { goal = value }
        if required.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
            required = [.caption]
        }
        if self.role != nil && !required.contains(.caption) && !required.contains(.reaction) { required.append(.caption) }
        if simultaneous && required.count < 2 { unsupported = "Choose two different channels to test overlap." }
        if has(Self.pitchRisingPre) || has(Self.pitchRisingPost) {
            pitchSlope = 1
        } else if has(Self.pitchFallingPre) || has(Self.pitchFallingPost) {
            pitchSlope = -1
        }
        if has(Self.levelRisingPre) || has(Self.levelRisingPost) {
            levelSlope = 1
        } else if has(Self.levelFallingPre) || has(Self.levelFallingPost) {
            levelSlope = -1
        }
        if has(Self.louderRegex) { levelSlope = 1 }
        if has(Self.quieterRegex) { levelSlope = -1 }
        if has(Self.orderedRegex) {
            guard required.count > 1 else {
                unsupported = "An ordered search needs two different channels."
                return
            }
            if simultaneous { unsupported = "Choose an onset order or an overlap." }
            ordered = true
            if has(Self.afterRegex) { required.reverse(); reactionLabels.reverse() }
            self.direction = .after
        }
        if reactionSteps.count == 2 && !ordered {
            unsupported = "Use then to follow a change in the same topic and speaker."
        }
        if let m = Self.withinRegex.firstMatch(in: text, range: fullRange) {
            let duration = nsText.substring(with: m.range(at: 1))
            if let value = Double(duration), value.isFinite {
                self.seconds = min(30, max(0.1, value))
                let clause = nsText.substring(with: m.range)
                text = text.replacingOccurrences(of: clause, with: " ")
                refreshNS()
            }
        }
        if let (_, value) = find(Self.secondsRegex) {
            self.quiet = max(0.2, Double(value) ?? Double(Self.numberWords.firstIndex(of: value) ?? 0))
            strictDuration = has(Self.strictSecondsRegex)
        }
        if let (_, value) = find(Self.percentRegex), let amount = Double(value) {
            self.pitch = max(5, amount)
            strictPitch = has(Self.strictPercentRegex)
        }
        if let (_, value) = find(Self.dbRegex), let amount = Double(value) {
            self.level = max(3, amount)
            strictLevel = has(Self.strictDbRegex)
        }
    }

    var explanation: String {
        if let unsupported { return unsupported }
        var labelIndex = 0
        var filters = required.map { kind in
            var name = kind.rawValue
            if kind == .pitch || kind == .level {
                let slope = kind == .pitch ? pitchSlope : levelSlope
                name += slope > 0 ? " ↑" : slope < 0 ? " ↓" : ""
            }
            switch kind {
            case .pitch: return name + (strictPitch ? " > " : " ≥ ") + String(format: "%g%%", pitch)
            case .level: return name + (strictLevel ? " > " : " ≥ ") + String(format: "%g dB", level)
            case .quiet, .gap: return name + (strictDuration ? " > " : " ≥ ") + String(format: "%g s", quiet)
            case .caption: return phrase.isEmpty ? name : "“" + phrase + "”"
            case .motion: return motion.isEmpty ? name : name + " · " + motion
            case .posture: return posture.isEmpty ? name : name + " · " + posture
            case .reaction:
                defer { labelIndex += 1 }
                return reactionLabels.indices.contains(labelIndex) ? (reactionLabels[labelIndex]?.title ?? name) : name
            case .goal: return goal.isEmpty ? name : name + " · " + goal
            }
        }
        if filters.isEmpty { filters = ["Two or more sources"] }
        var output = filters.joined(separator: ordered ? " → " : (simultaneous ? " ∩ " : "  +  "))
        if !simultaneous { output += String(format: "   ·   %g s", seconds) }
        if let reactionTopic { output += "  ·  " + reactionTopic }
        if let reactionEvidence { output += "  ·  " + reactionEvidence.rawValue }
        if let track { output += "  ·  Track #\(track)" }
        if let role { output += "  ·  " + role.rawValue + " captions" }
        if let audio { output += "  ·  " + audio.label }
        if let interval { output += "  ·  " + HUDTime.precise(interval.lowerBound) + "–" + HUDTime.precise(interval.upperBound) }
        return output
    }

    @inline(__always)
    private static func containsASCIIInsensitive(_ haystack: String, lowerNeedle: String) -> Bool {
        let nBytes = lowerNeedle.utf8
        let hBytes = haystack.utf8
        let nCount = nBytes.count
        if nCount == 0 { return true }
        let hCount = hBytes.count
        if hCount < nCount { return false }
        // Fast pure-ASCII path (avoids String.lowercased() allocation and ICU collation).
        var allASCII = true
        for b in nBytes where b >= 0x80 { allASCII = false; break }
        if allASCII {
            for b in hBytes where b >= 0x80 { allASCII = false; break }
        }
        guard allASCII else { return haystack.localizedStandardContains(lowerNeedle) }
        return haystack.utf8.withContiguousStorageIfAvailable { hBuf -> Bool in
            lowerNeedle.utf8.withContiguousStorageIfAvailable { nBuf -> Bool in
                let first = nBuf[0]
                let limit = hCount - nCount
                var i = 0
                while i <= limit {
                    var b = hBuf[i]
                    if b >= 65 && b <= 90 { b &+= 32 }
                    if b == first {
                        var j = 1
                        while j < nCount {
                            var c = hBuf[i &+ j]
                            if c >= 65 && c <= 90 { c &+= 32 }
                            if c != nBuf[j] { break }
                            j &+= 1
                        }
                        if j == nCount { return true }
                    }
                    i &+= 1
                }
                return false
            } ?? haystack.localizedStandardContains(lowerNeedle)
        } ?? haystack.localizedStandardContains(lowerNeedle)
    }

    func accepts(_ cue: borrowing CorrelationEngine.Cue) -> Bool {
        if let interval, !interval.contains(cue.start) || !interval.contains(cue.end) ||
            (cue.confirmation ?? cue.end) > interval.upperBound { return false }
        if let origin = cue.audio, let audio, origin != audio { return false }
        switch cue.kind {
        case .pitch, .level:
            let slope = cue.kind == .pitch ? pitchSlope : levelSlope
            guard let change = cue.change, slope == 0 || Double(slope) * change > 0 else { return false }
            let threshold = cue.kind == .pitch ? pitch : level
            let strict = cue.kind == .pitch ? strictPitch : strictLevel
            return strict ? abs(change) > threshold + 0.00001 : abs(change) >= threshold - 0.00001
        case .quiet, .gap:
            let length = cue.end - cue.start
            return strictDuration ? length > quiet + 0.00001 : length >= quiet - 0.00001
        case .motion, .posture:
            guard track == nil || track == cue.track else { return false }
            let term = cue.kind == .motion ? motion : posture
            return term.isEmpty || Self.containsASCIIInsensitive(cue.label, lowerNeedle: term)
        case .reaction:
            // Reactions are opt-in search lanes. They never change the default
            // match set or appear incidentally in an unrelated query.
            guard !reactionLabels.isEmpty, let info = cue.reaction,
                  role == nil || role == cue.role,
                  track == nil || (cue.track == track && cue.sourceEpoch != nil),
                  reactionEvidence == nil || reactionEvidence == info.evidence,
                  reactionTopic == nil || reactionTopic == info.topic.lowercased() else { return false }
            return reactionLabels.contains { $0 == nil || ($0 == info.label && !info.resolved) }
        case .caption:
            return (role == nil || role == cue.role) &&
                (phrase.isEmpty || Self.containsASCIIInsensitive(cue.excerpt, lowerNeedle: phrase))
        case .goal:
            switch goal {
            case "proposal": return cue.label.contains("proposed")
            case "objection": return cue.label.contains("objection") || cue.label.contains("concern")
            case "commitment":
                return cue.label == "Buyer action · date open" ||
                    cue.label == "Action with owner and date" ||
                    cue.label == "Next step accepted"
            default: return true
            }
        }
    }
}

extension CorrelationEngine {
    private struct Lane: Hashable {
        let kind: Kind
        var epoch: UInt64?
        var track: Int?
        var audio: SearchAudio?
    }

    private final class Positions {
        var ids: [Int] = []
        var ends: [Double] = []

        @inline(__always)
        func append(_ i: Int, end: Double) {
            ids.append(i)
            ends.append(max(ends.last ?? 0, end))
        }

        @inline(__always)
        func lowerBound(_ before: (Int) -> Bool) -> Int {
            var low = 0, high = ids.count
            while low < high {
                let mid = (low + high) >> 1
                if before(mid) { low = mid &+ 1 } else { high = mid }
            }
            return low
        }
    }

    /// Trivial zero-ARC projection of `Cue` for hot lane indexing and window scanning.
    private struct LightCue {
        let origIndex: Int
        let start: Double
        let end: Double
        let kind: Kind
        let kindOrd: UInt8
        let familyBit: UInt8
        let hasVisual: Bool
        let epoch: UInt64
        let track: Int
        let hasTrack: Bool
        let audio: SearchAudio?
        let hasReaction: Bool
    }

    /// Roles apply to caption anchors. Neither a track nor an audio mix
    /// identifies a speaker.
    private struct Scope {
        var visual: (UInt64, Int)?
        var audio: SearchAudio?
        var reactionID: String?

        @inline(__always)
        mutating func include(_ cue: LightCue, cuesBuf: UnsafeBufferPointer<Cue>) {
            if cue.hasVisual { visual = (cue.epoch, cue.track) }
            if let source = cue.audio { audio = source }
            if cue.hasReaction, let info = cuesBuf[cue.origIndex].reaction { reactionID = info.id }
        }

        @inline(__always)
        func accepts(_ cue: LightCue, cuesBuf: UnsafeBufferPointer<Cue>) -> Bool {
            if let source = cue.audio, let audio, source != audio { return false }
            if let reactionID, cue.hasReaction, let next = cuesBuf[cue.origIndex].reaction, next.previous != reactionID { return false }
            if cue.hasTrack, let visual, cue.track != visual.1 || !cue.hasVisual || cue.epoch != visual.0 { return false }
            return true
        }
    }

    private struct Span {
        var start, end: Double

        @inline(__always)
        func intersection(_ start2: Double, _ end2: Double) -> Span? {
            let a = max(start, start2), b = min(end, end2)
            // Captions and measured windows are half-open. A point marker
            // may coincide with another point, or lie inside a window.
            guard a < b || (a == b && (start == end || a < end) &&
                (start2 == end2 || a < end2)) else { return nil }
            return Span(start: a, end: b)
        }
    }

    @inline(__always)
    private static func kindOrdinal(_ kind: Kind) -> Int {
        switch kind {
        case .motion: 0
        case .posture: 1
        case .pitch: 2
        case .level: 3
        case .reaction: 4
        case .quiet: 5
        case .gap: 6
        case .caption: 7
        case .goal: 8
        }
    }

    @inline(__always)
    private static func familyBit(_ kind: Kind) -> UInt8 {
        switch kind {
        case .motion, .posture: 1 << 0
        case .pitch, .level, .quiet: 1 << 1
        case .gap, .caption, .goal: 1 << 2
        case .reaction: 1 << 3
        }
    }

    @inline(__always)
    private static func audioLaneIndex(_ kind: Kind, _ audio: SearchAudio) -> Int {
        let k: Int
        switch kind {
        case .pitch: k = 0
        case .level: k = 1
        case .quiet: k = 2
        default: return -1
        }
        let a: Int
        switch audio {
        case .recording: a = 0
        case .app: a = 1
        case .microphone: a = 2
        }
        return k * 3 + a
    }

    func search(_ query: CorrelationQuery) -> [Match] {
        guard query.unsupported == nil else { return [] }
        let isSimultaneous = query.simultaneous
        let isOrdered = query.ordered
        let noReactions = query.reactionLabels.isEmpty
        let needsContextCues = !isOrdered && !isSimultaneous && noReactions
        var requiredKindMask: UInt16 = 0
        for req in query.required {
            requiredKindMask |= (1 << UInt16(Self.kindOrdinal(req)))
        }
        let filterByRequiredKinds = !needsContextCues && requiredKindMask != 0

        return cues.withUnsafeBufferPointer { cuesBuf -> [Match] in
            @inline(__always)
            func matchesReaction(_ lc: LightCue, index: Int) -> Bool {
                guard lc.hasReaction, let reaction = cuesBuf[lc.origIndex].reaction else { return true }
                guard query.reactionLabels.indices.contains(index) else { return false }
                guard let expected = query.reactionLabels[index] else { return true }
                return expected == reaction.label && !reaction.resolved
            }

            var pool: [LightCue] = []
            pool.reserveCapacity(cuesBuf.count)
            let generalLanes: [Positions] = (0..<9).map { _ in Positions() }
            let audioLanes: [Positions] = (0..<9).map { _ in Positions() }
            var visualLanes: [Lane: Positions] = [:]

            for idx in 0..<cuesBuf.count {
                if (idx & 255) == 0 && Task.isCancelled { return [] }
                let k = cuesBuf[idx].kind
                let ord = Self.kindOrdinal(k)
                if filterByRequiredKinds && (requiredKindMask & (1 << UInt16(ord))) == 0 {
                    continue
                }
                guard query.accepts(cuesBuf[idx]) else { continue }
                let start = cuesBuf[idx].start
                let end = cuesBuf[idx].end
                let ep = cuesBuf[idx].sourceEpoch
                let tr = cuesBuf[idx].track
                let au = cuesBuf[idx].audio
                let hasVis = (ep != nil && tr != nil)
                let lc = LightCue(
                    origIndex: idx,
                    start: start,
                    end: end,
                    kind: k,
                    kindOrd: UInt8(ord),
                    familyBit: Self.familyBit(k),
                    hasVisual: hasVis,
                    epoch: ep ?? 0,
                    track: tr ?? 0,
                    hasTrack: tr != nil,
                    audio: au,
                    hasReaction: cuesBuf[idx].reaction != nil
                )
                let poolIdx = pool.count
                pool.append(lc)
                generalLanes[ord].append(poolIdx, end: end)
                switch k {
                case .motion, .posture:
                    if hasVis {
                        let key = Lane(kind: k, epoch: ep, track: tr)
                        if let existing = visualLanes[key] {
                            existing.append(poolIdx, end: end)
                        } else {
                            let pos = Positions()
                            pos.append(poolIdx, end: end)
                            visualLanes[key] = pos
                        }
                    }
                case .quiet, .pitch, .level:
                    if let au {
                        audioLanes[Self.audioLaneIndex(k, au)].append(poolIdx, end: end)
                    }
                default:
                    break
                }
            }
            for req in query.required {
                if generalLanes[Self.kindOrdinal(req)].ids.isEmpty { return [] }
            }

            @inline(__always)
            func laneFor(_ kind: Kind, scope: Scope) -> Positions? {
                switch kind {
                case .motion, .posture:
                    if let visual = scope.visual {
                        return visualLanes[Lane(kind: kind, epoch: visual.0, track: visual.1)]
                    }
                    let g = generalLanes[Self.kindOrdinal(kind)]
                    return g.ids.isEmpty ? nil : g
                case .quiet, .pitch, .level:
                    if let audio = scope.audio {
                        let a = audioLanes[Self.audioLaneIndex(kind, audio)]
                        return a.ids.isEmpty ? nil : a
                    }
                    let g = generalLanes[Self.kindOrdinal(kind)]
                    return g.ids.isEmpty ? nil : g
                default:
                    let g = generalLanes[Self.kindOrdinal(kind)]
                    return g.ids.isEmpty ? nil : g
                }
            }

            var left = 0, right = 0
            var result: [Match] = []
            var previousEnd = -Double.infinity
            var selected: [Int] = []
            selected.reserveCapacity(16)
            let firstRequired = query.required.first
            let reqCount = query.required.count
            let queryTrack = query.track
            let queryAudio = query.audio
            let poolCount = pool.count

            pool.withUnsafeBufferPointer { poolBuf in
                guard let pp = poolBuf.baseAddress else { return }
                for i in 0..<poolCount {
                    if (i & 255) == 0 && Task.isCancelled { result = []; return }
                    let anchor = pp[i]
                    if let first = firstRequired {
                        guard anchor.kind == first, matchesReaction(anchor, index: 0) else { continue }
                    } else if let qt = queryTrack {
                        guard anchor.hasTrack && anchor.track == qt else { continue }
                    } else if anchor.start <= previousEnd { continue }
                    let start = anchor.start - (query.direction == .after ? 0 : query.seconds)
                    let end = anchor.start + (query.direction == .before ? 0 : query.seconds)
                    while left < i && pp[left].start < start { left &+= 1 }
                    while right < poolCount && pp[right].start <= end { right &+= 1 }
                    selected.removeAll(keepingCapacity: true)
                    selected.append(i)
                    var scope = Scope()
                    scope.include(anchor, cuesBuf: cuesBuf)

                    func match(_ position: Int, after last: Double, common: Span) -> Bool {
                        guard position < reqCount else { return true }
                        let kind = query.required[position]
                        guard let lane = laneFor(kind, scope: scope) else { return false }
                        let lo = lane.lowerBound { slot in
                            if isSimultaneous { return lane.ends[slot] < common.start }
                            let id = lane.ids[slot]
                            return id < left || (isOrdered && pp[id].start <= last)
                        }
                        let laneCount = lane.ids.count
                        for slot in lo..<laneCount {
                            if (slot & 255) == 0 && Task.isCancelled { return false }
                            let id = lane.ids[slot], cue = pp[id]
                            guard isSimultaneous ? cue.start <= common.end : id < right else { break }
                            guard !selected.contains(id), scope.accepts(cue, cuesBuf: cuesBuf),
                                  matchesReaction(cue, index: scope.reactionID == nil ? 0 : 1) else { continue }
                            guard let span = isSimultaneous ? common.intersection(cue.start, cue.end) : common else { continue }
                            let previous = scope
                            scope.include(cue, cuesBuf: cuesBuf)
                            selected.append(id)
                            if match(position + 1, after: cue.start, common: span) { return true }
                            selected.removeLast()
                            scope = previous
                            if !isSimultaneous && cue.audio == nil && !cue.hasTrack && !cue.hasReaction { break }
                        }
                        return false
                    }
                    guard match(1, after: anchor.start, common: Span(start: anchor.start, end: anchor.end)) else { continue }
                    var kindMask: UInt16 = 0
                    var familyMask: UInt8 = 0
                    for id in selected {
                        let lc = pp[id]
                        kindMask |= (1 << UInt16(lc.kindOrd))
                        familyMask |= lc.familyBit
                    }
                    if needsContextCues {
                        for kind in Kind.allCases {
                            let bit: UInt16 = 1 << UInt16(Self.kindOrdinal(kind))
                            guard (kindMask & bit) == 0, let lane = laneFor(kind, scope: scope) else { continue }
                            let lo = lane.lowerBound { lane.ids[$0] < left }
                            guard lo < lane.ids.count, lane.ids[lo] < right else { continue }
                            let id = lane.ids[lo]
                            if !selected.contains(id) { selected.append(id) }
                            scope.include(pp[id], cuesBuf: cuesBuf)
                            kindMask |= bit
                            familyMask |= Self.familyBit(kind)
                        }
                        for offset in 1...14 where selected.count < 14 {
                            let loID = i - offset
                            if loID >= left && loID < right && scope.accepts(pp[loID], cuesBuf: cuesBuf) && !selected.contains(loID) {
                                selected.append(loID)
                                scope.include(pp[loID], cuesBuf: cuesBuf)
                            }
                            if selected.count >= 14 { break }
                            let hiID = i + offset
                            if hiID >= left && hiID < right && scope.accepts(pp[hiID], cuesBuf: cuesBuf) && !selected.contains(hiID) {
                                selected.append(hiID)
                                scope.include(pp[hiID], cuesBuf: cuesBuf)
                            }
                        }
                    }
                    if reqCount == 0 && queryTrack == nil && familyMask.nonzeroBitCount < 2 { continue }
                    if queryTrack != nil && scope.visual == nil { continue }
                    if queryAudio != nil && scope.audio == nil { continue }
                    selected.sort()
                    var matchCues: [Cue] = []
                    matchCues.reserveCapacity(selected.count)
                    for id in selected { matchCues.append(cuesBuf[pp[id].origIndex]) }
                    result.append(Match(id: i, anchor: anchor.start, cues: matchCues))
                    previousEnd = end
                }
            }
            return result
        }
    }
}
