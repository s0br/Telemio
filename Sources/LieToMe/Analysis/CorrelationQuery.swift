import Foundation

/// A small local query language. Parsed filters are shown to the reviewer.
struct CorrelationQuery: Sendable, Equatable {
    typealias Kind = CorrelationEngine.Kind
    enum Direction: String, CaseIterable, Sendable {
        case around = "Either side", before = "Before", after = "After"
    }

    var seconds: Double
    var pitch: Double
    var level: Double
    var quiet: Double
    var direction: Direction
    var required: [Kind] = []
    var track: Int?
    var phrase = ""
    var motion = ""
    var posture = ""
    var goal = ""
    var pitchSlope = 0
    var levelSlope = 0
    var unsupported: String?
    var ordered = false
    var strictDuration = false
    var strictPitch = false
    var strictLevel = false

    init(_ raw: String = "", seconds: Double = 4, pitch: Double = 15, level: Double = 8,
         quiet: Double = 0.7, direction: Direction = .around) {
        self.seconds = min(30, max(0.1, seconds))
        self.pitch = max(5, pitch)
        self.level = max(3, level)
        self.quiet = max(0.2, quiet)
        self.direction = direction

        var text = String(raw.lowercased().prefix(360)).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return }

        func find(_ pattern: String) -> (Int, String)? {
            let source = text as NSString
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: source.length)) else { return nil }
            return (m.range.location, source.substring(with: m.range(at: m.numberOfRanges - 1)))
        }
        if let (_, quote) = find(#"["“]([^"”]+)["”]"#) {
            phrase = quote
            text = text.replacingOccurrences(of: quote, with: " ")
        }
        if find(#"(?:<|≤|less than|shorter than|at most|under)\s*\d"#) != nil {
            unsupported = "Use a minimum threshold, such as pause > 2s."
        }
        if find(#"\d\s*(?:hz|dbfs)\b"#) != nil {
            unsupported = "Use changes such as pitch > 15% or level > 8 dB."
        }
        if let (_, number) = find(#"\btrack\s*#?\s*(\d+)"#) { track = Int(number) }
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
        var parsed: [(Int, Kind)] = []
        for (kind, pattern) in kinds {
            if let (pos, _) = find(pattern) { parsed.append((pos, kind)) }
        }
        if !phrase.isEmpty { parsed.append((find(#"["“]"#)?.0 ?? 0, .caption)) }
        for (_, kind) in parsed.sorted(by: { $0.0 < $1.0 }) {
            if kind == .caption && phrase.isEmpty && parsed.contains(where: { $0.1 == .gap }) { continue }
            if !required.contains(kind) { required.append(kind) }
        }
        if let (_, value) = find(#"\b(blink|nod|pupil|eye|mouth|lip|brow|head)s?\b"#) {
            motion = value
        }
        if let (_, value) = find(#"\b(lean|shoulder|hand|wrist|fidget)s?\b"#) {
            posture = (value == "hand" || value == "fidget") ? "wrist" : value
        }
        if find(#"\bgaze\b"#) != nil { motion = "pupil" }
        if let (_, value) = find(#"\b(commitment|proposal|objection)s?\b"#) { goal = value }
        if required.isEmpty && track == nil { phrase = text; required = [.caption] }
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
        if required.count > 1 && find(#"\b(then|followed by|subsequently|before|after)\b"#) != nil {
            ordered = true
            if find(#"\bafter\b"#) != nil { required.reverse() }
            self.direction = .after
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
            case .goal: return goal.isEmpty ? name : name + " · " + goal
            }
        }
        if filters.isEmpty { filters = ["Two or more sources"] }
        if let track { filters.append("Track #\(track)") }
        return filters.joined(separator: ordered ? " → " : "  +  ") + String(format: "   ·   %g s", seconds)
    }

    func accepts(_ cue: CorrelationEngine.Cue) -> Bool {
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
        case .caption:
            return phrase.isEmpty || cue.excerpt.localizedStandardContains(phrase)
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
    /// A single sweep over time, with no pairwise search over the whole meeting.
    /// Match each anchor once. A given track filter applies only to visual events.
    func search(_ query: CorrelationQuery) -> [Match] {
        guard query.unsupported == nil else { return [] }
        let pool = cues.filter(query.accepts)
        var byKind: [Kind: [Int]] = [:]
        for i in pool.indices { byKind[pool[i].kind, default: []].append(i) }
        var left = 0, right = 0
        var result: [Match] = []
        var previousEnd = -Double.infinity
        for (i, anchor) in pool.enumerated() {
            if Task.isCancelled { return [] }
            if let first = query.required.first {
                guard anchor.kind == first else { continue }
            } else if query.track != nil {
                guard anchor.track == query.track else { continue }
            } else {
                // Do not emit a new match for each overlapping window of the same cluster.
                guard anchor.start > previousEnd else { continue }
            }
            let start = anchor.start - (query.direction == .after ? 0 : query.seconds)
            let end = anchor.start + (query.direction == .before ? 0 : query.seconds)
            while left < i && pool[left].start < start { left += 1 }
            while right < pool.count && pool[right].start <= end { right += 1 }
            // Find one representative of each channel via its ordered list.
            // Even coincident subtitles cannot make each candidate scan an entire meeting.
            func first(_ kind: Kind, atOrAfter lower: Int) -> Int? {
                guard let indices = byKind[kind] else { return nil }
                var a = 0, b = indices.count
                while a < b {
                    let m = a + (b - a) / 2
                    if indices[m] < lower { a = m + 1 } else { b = m }
                }
                return a < indices.count && indices[a] < right ? indices[a] : nil
            }
            var selected: Set<Int> = [i]
            var last = i
            var found = true
            for kind in query.required.dropFirst() {
                guard let index = first(kind, atOrAfter: query.ordered ? last : left) else {
                    found = false
                    break
                }
                selected.insert(index)
                last = index
            }
            guard found else { continue }
            var kinds = Set(selected.map { pool[$0].kind })
            for kind in Kind.allCases where !kinds.contains(kind) {
                if let idx = first(kind, atOrAfter: left) { selected.insert(idx); kinds.insert(kind) }
            }
            if query.required.isEmpty && Set(kinds.map(\.family)).count < 2 { continue }
            if query.track != nil && !kinds.contains(.motion) && !kinds.contains(.posture) { continue }
            // Prefer nearby detail while preserving every required cue.
            for offset in 1...14 {
                if selected.count < 14 && i - offset >= left { selected.insert(i - offset) }
                if selected.count < 14 && i + offset < right { selected.insert(i + offset) }
            }
            let picked = selected.sorted().map { pool[$0] }
            result.append(Match(id: i, anchor: anchor.start, cues: picked))
            previousEnd = end
        }
        return result
    }
}
