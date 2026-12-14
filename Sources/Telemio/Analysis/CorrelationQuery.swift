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

        func find(_ pattern: String) -> (Int, String)? {
            let source = text as NSString
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: source.length)) else { return nil }
            return (m.range.location, source.substring(with: m.range(at: m.numberOfRanges - 1)))
        }
        if text.contains(where: { "\"“”".contains($0) }) {
            guard text.filter({ "\"“”".contains($0) }).count == 2,
                  let (_, quote) = find(#"["“]([^"”]+)["”]"#),
                  !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                unsupported = "Use one complete quoted phrase."
                return
            }
            phrase = quote
            text = text.replacingOccurrences(of: #"["“][^"”]+["”]"#, with: " \" ", options: .regularExpression)
        }
        let reactionSteps = reactionTerms(&text)
        guard unsupported == nil else { return }
        if find(#"(?:<|≤|less than|shorter than|at most|under)\s*\d"#) != nil {
            unsupported = "Use a minimum threshold, such as pause > 2s."
        }
        if find(#"\d\s*(?:hz|dbfs)\b"#) != nil {
            unsupported = "Use changes such as pitch > 15% or level > 8 dB."
        }
        let kinds: [(Kind, String)] = [
            (.motion, #"\b(?:face|facial|eyes?|brows?|mouth|blinks?|nods?|pupil|lip|head|gaze|asymmetry)\b"#),
            (.posture, #"\b(?:posture|body|shoulders?|leans?|hands?|wrists?|fidget|gestures?)\b"#),
            (.pitch, #"\b(?:pitch|hz|f0)\b"#),
            (.level, #"\b(?:level|volume|louder|quieter|loudness|db)\b"#),
            (.quiet, #"\b(?:pause[ds]?|silence|quiet)\b"#),
            (.gap, #"\bgaps?\b"#),
            (.caption, #"\b(?:captions?|transcript)\b"#),
            (.goal, #"\b(?:goals?|milestones?|commitments?|proposals?|objections?)\b"#)
        ]
        var parsed: [(Int, Kind)] = reactionSteps
        for (kind, pattern) in kinds {
            if let (pos, _) = find(pattern) { parsed.append((pos, kind)) }
        }
        if !phrase.isEmpty { parsed.append((find(#"["“]"#)?.0 ?? 0, .caption)) }
        for (_, kind) in parsed.sorted(by: { $0.0 < $1.0 }) {
            if kind == .caption && phrase.isEmpty && parsed.contains(where: { $0.1 == .gap }) { continue }
            if kind == .reaction || !required.contains(kind) { required.append(kind) }
        }
        if let (_, value) = find(#"\b(blink|nod|pupil|eye|mouth|lip|brow|head)s?\b"#) {
            motion = value
        }
        if let (_, value) = find(#"\b(lean|shoulder|hand|wrist|fidget)s?\b"#) {
            posture = (value == "hand" || value == "fidget") ? "wrist" : value
        }
        if find(#"\bgaze\b"#) != nil { motion = "pupil" }
        if let (_, value) = find(#"\b(commitment|proposal|objection)s?\b"#) { goal = value }
        if required.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
            required = [.caption]
        }
        if self.role != nil && !required.contains(.caption) && !required.contains(.reaction) { required.append(.caption) }
        if simultaneous && required.count < 2 { unsupported = "Choose two different channels to test overlap." }
        func trend(_ subject: String) -> Int {
            let rising = #"(?:higher|increas\w*|rise|rises|rising|up|louder|rose)"#
            let falling = #"(?:lower|decreas\w*|drop\w*|down|quieter|fall\w*|fell)"#
            for (term, sign) in [(rising, 1), (falling, -1)] {
                if find(#"\b"# + term + #"\s+(?:in\s+)?"# + subject + #"\b"#) != nil ||
                    find(#"\b"# + subject + #"\s+(?:went\s+)?"# + term + #"\b"#) != nil { return sign }
            }
            return 0
        }
        pitchSlope = trend("(?:pitch|f0)")
        levelSlope = trend("(?:level|volume|loudness)")
        if find(#"\blouder\b"#) != nil { levelSlope = 1 }
        if find(#"\bquieter\b"#) != nil { levelSlope = -1 }
        if find(#"\b(then|followed by|subsequently|before|after)\b"#) != nil {
            guard required.count > 1 else {
                unsupported = "An ordered search needs two different channels."
                return
            }
            if simultaneous { unsupported = "Choose an onset order or an overlap." }
            ordered = true
            if find(#"\bafter\b"#) != nil { required.reverse(); reactionLabels.reverse() }
            self.direction = .after
        }
        if reactionSteps.count == 2 && !ordered {
            unsupported = "Use then to follow a change in the same topic and speaker."
        }
        if let (_, duration) = find(#"\bwithin\s+(\d+(?:\.\d+)?)\s*(?:s|sec|seconds?)\b"#),
           let value = Double(duration), value.isFinite {
            self.seconds = min(30, max(0.1, value))
            if let (_, clause) = find(#"\bwithin\s+\d+(?:\.\d+)?\s*(?:s|sec|seconds?)\b"#) {
                text = text.replacingOccurrences(of: clause, with: " ")
            }
        }
        let number = #"(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten)"#
        let strict = #"(?:>(?!=)|more than|longer than|over)\s*"#
        if let (_, value) = find(number + #"\s*(?:s|sec|seconds?)\b"#) {
            let words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
            self.quiet = max(0.2, Double(value) ?? Double(words.firstIndex(of: value) ?? 0))
            strictDuration = find(strict + number + #"\s*(?:s|sec|seconds?)\b"#) != nil
        }
        if let (_, value) = find(number + #"\s*%"#), let amount = Double(value) {
            self.pitch = max(5, amount)
            strictPitch = find(strict + number + #"\s*%"#) != nil
        }
        if let (_, value) = find(number + #"\s*db\b"#), let amount = Double(value) {
            self.level = max(3, amount)
            strictLevel = find(strict + number + #"\s*db\b"#) != nil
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

    func accepts(_ cue: CorrelationEngine.Cue) -> Bool {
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
            return term.isEmpty || cue.label.lowercased().contains(term)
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
            return (role == nil || role == cue.role) && (phrase.isEmpty || cue.excerpt.localizedStandardContains(phrase))
        case .goal:
            switch goal {
            case "proposal": return cue.label.contains("proposed")
            case "objection": return cue.label.contains("objection") || cue.label.contains("concern")
            case "commitment": return ["Buyer action · date open", "Action with owner and date", "Next step accepted"].contains(cue.label)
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

    private struct Positions {
        var ids: [Int] = []
        var ends: [Double] = []

        mutating func append(_ i: Int, _ cue: Cue) {
            ids.append(i)
            ends.append(max(ends.last ?? 0, cue.end))
        }

        func lowerBound(_ before: (Int) -> Bool) -> Int {
            var low = 0, high = ids.count
            while low < high {
                let mid = (low + high) / 2
                if before(mid) { low = mid + 1 } else { high = mid }
            }
            return low
        }
    }

    /// Roles apply to caption anchors. Neither a track nor an audio mix
    /// identifies a speaker.
    private struct Scope {
        var visual: (UInt64, Int)?
        var audio: SearchAudio?
        var reactionID: String?

        mutating func include(_ cue: Cue) {
            if let epoch = cue.sourceEpoch, let track = cue.track { visual = (epoch, track) }
            if let source = cue.audio { audio = source }
            if let info = cue.reaction { reactionID = info.id }
        }

        func lane(_ kind: Kind) -> Lane {
            switch kind {
            case .motion, .posture: Lane(kind: kind, epoch: visual?.0, track: visual?.1)
            case .quiet, .pitch, .level: Lane(kind: kind, audio: audio)
            default: Lane(kind: kind)
            }
        }

        func accepts(_ cue: Cue) -> Bool {
            if let source = cue.audio, let audio, source != audio { return false }
            if let reactionID, let next = cue.reaction, next.previous != reactionID { return false }
            if let track = cue.track, let visual, track != visual.1 || cue.sourceEpoch != visual.0 { return false }
            return true
        }
    }

    private struct Span {
        var start, end: Double

        func intersection(_ cue: Cue) -> Span? {
            let a = max(start, cue.start), b = min(end, cue.end)
            // Captions and measured windows are half-open. A point marker
            // may coincide with another point, or lie inside a window.
            guard a < b || (a == b && (start == end || a < end) &&
                (cue.start == cue.end || a < cue.end)) else { return nil }
            return Span(start: a, end: b)
        }
    }

    func search(_ query: CorrelationQuery) -> [Match] {
        guard query.unsupported == nil else { return [] }
        func matchesReaction(_ cue: Cue, index: Int) -> Bool {
            guard let reaction = cue.reaction else { return true }
            guard query.reactionLabels.indices.contains(index) else { return false }
            guard let expected = query.reactionLabels[index] else { return true }
            return expected == reaction.label && !reaction.resolved
        }
        let pool = cues.filter { !Task.isCancelled && query.accepts($0) }
        var lanes: [Lane: Positions] = [:]
        for (i, cue) in pool.enumerated() {
            if Task.isCancelled { return [] }
            let general = Lane(kind: cue.kind)
            lanes[general, default: Positions()].append(i, cue)
            var scope = Scope()
            scope.include(cue)
            let specific = scope.lane(cue.kind)
            if general != specific { lanes[specific, default: Positions()].append(i, cue) }
        }
        guard query.required.allSatisfy({ lanes[Lane(kind: $0)] != nil }) else { return [] }
        var left = 0, right = 0
        var result: [Match] = []
        var previousEnd = -Double.infinity
        for (i, anchor) in pool.enumerated() {
            if Task.isCancelled { return [] }
            if let first = query.required.first {
                guard anchor.kind == first, matchesReaction(anchor, index: 0) else { continue }
            } else if query.track != nil {
                guard anchor.track == query.track else { continue }
            } else if anchor.start <= previousEnd { continue }
            let start = anchor.start - (query.direction == .after ? 0 : query.seconds)
            let end = anchor.start + (query.direction == .before ? 0 : query.seconds)
            while left < i && pool[left].start < start { left += 1 }
            while right < pool.count && pool[right].start <= end { right += 1 }
            var selected: Set<Int> = [i]
            var scope = Scope()
            scope.include(anchor)
            // Binary lookup per required lane. Ordered searches compare
            // distinct onsets, even if the source array happens to be tied.
            func match(_ position: Int, after last: Double, common: Span) -> Bool {
                guard position < query.required.count else { return true }
                let kind = query.required[position]
                guard let lane = lanes[scope.lane(kind)] else { return false }
                let lo = lane.lowerBound { slot in
                    if query.simultaneous { return lane.ends[slot] < common.start }
                    let id = lane.ids[slot]
                    return id < left || (query.ordered && pool[id].start <= last)
                }
                for slot in lo..<lane.ids.count {
                    if Task.isCancelled { return false }
                    let id = lane.ids[slot], cue = pool[id]
                    guard query.simultaneous ? cue.start <= common.end : id < right else { break }
                    guard !selected.contains(id), scope.accepts(cue),
                          matchesReaction(cue, index: scope.reactionID == nil ? 0 : 1) else { continue }
                    guard let span = query.simultaneous ? common.intersection(cue) : common else { continue }
                    let previous = scope
                    scope.include(cue)
                    selected.insert(id)
                    if match(position + 1, after: cue.start, common: span) { return true }
                    selected.remove(id)
                    scope = previous
                    // Later onsets cannot help an ordered suffix unless they
                    // select a different visual track or audio stream.
                    if !query.simultaneous && cue.audio == nil && cue.track == nil && cue.reaction == nil { break }
                }
                return false
            }
            guard match(1, after: anchor.start, common: Span(start: anchor.start, end: anchor.end)) else { continue }
            var kinds = Set(selected.map { pool[$0].kind })
            if !query.ordered && !query.simultaneous && query.reactionLabels.isEmpty {
                for kind in Kind.allCases where !kinds.contains(kind) {
                    guard let lane = lanes[scope.lane(kind)] else { continue }
                    let lo = lane.lowerBound { lane.ids[$0] < left }
                    guard lo < lane.ids.count, lane.ids[lo] < right else { continue }
                    let id = lane.ids[lo]
                    selected.insert(id)
                    scope.include(pool[id])
                    kinds.insert(kind)
                }
                for offset in 1...14 {
                    for id in [i - offset, i + offset] where selected.count < 14 && id >= left && id < right &&
                        scope.accepts(pool[id]) {
                        selected.insert(id)
                        scope.include(pool[id])
                    }
                }
            }
            if query.required.isEmpty && query.track == nil && Set(kinds.map(\.family)).count < 2 { continue }
            if query.track != nil && scope.visual == nil { continue }
            if query.audio != nil && scope.audio == nil { continue }
            result.append(Match(id: i, anchor: anchor.start, cues: selected.sorted().map { pool[$0] }))
            previousEnd = end
        }
        return result
    }
}
