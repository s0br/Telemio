import Foundation

enum SearchRole: String, Codable, Sendable, CaseIterable {
    case buyer, seller, unassigned
}

enum SearchAudio: String, Codable, Sendable, CaseIterable {
    case recording, app, microphone

    var label: String {
        switch self {
        case .recording: "Recording"
        case .app: "App mix"
        case .microphone: "Microphone"
        }
    }
}

struct SearchRoles: Sendable, Equatable {
    var sellers: Set<String> = []
    var buyers: Set<String> = []

    func role(for speaker: String) -> SearchRole {
        guard !speaker.isEmpty, buyers.contains(speaker) != sellers.contains(speaker) else { return .unassigned }
        return buyers.contains(speaker) ? .buyer : .seller
    }
}

extension CorrelationQuery {
    private static let roleRegex = try! NSRegularExpression(pattern: #"\brole\s*:\s*(\w+)"#)
    private static let sourceRegex = try! NSRegularExpression(pattern: #"\bsource\s*:\s*(\w+)"#)
    private static let trackRegex = try! NSRegularExpression(pattern: #"\btrack\s*#?\s*(\d+)\b"#)
    private static let leftoverScopeRegex = try! NSRegularExpression(pattern: #"\b(?:track|role|source)\b"#)
    private static let rangeRegex = try! NSRegularExpression(pattern: #"\bfrom\s+([\d:.]+s?\s+to\s+[\d:.]+s?)\b"#)
    private static let partialRangeRegex = try! NSRegularExpression(pattern: #"\bfrom\s+[\d:-]"#)
    private static let simultaneousRegex = try! NSRegularExpression(
        pattern: #"\b(?:overlap(?:s|ping)?|during|while|simultaneous(?:ly)?|at the same time)\b"#
    )
    private static let topicFilterRegex = try! NSRegularExpression(pattern: #"\btopic\s*:\s*([\w-]+)"#)
    private static let evidenceFilterRegex = try! NSRegularExpression(pattern: #"\bevidence\s*:\s*([\w-]+)"#)
    private static let emptyTopicEvidenceRegex = try! NSRegularExpression(pattern: #"\b(?:topic|evidence)\s*:"#)
    private static let emptyReactionRegex = try! NSRegularExpression(pattern: #"\breaction\s*:\s*(?:$|[^\w\s])"#)
    private static let reactionAliases: [String: ReactionLabel] = [
        "frustration": .frustrated, "boredom": .bored,
        "interest": .interested, "annoyance": .annoyed, "happiness": .happy, "curiosity": .curious,
        "enthusiasm": .enthusiastic, "hesitation": .hesitant, "confusion": .confused,
        "concern": .concerned, "worried": .concerned, "skepticism": .skeptical, "sceptical": .skeptical,
        "surprise": .surprised, "disappointment": .disappointed, "reassurance": .reassured,
        "relief": .relieved, "impatience": .impatient, "satisfaction": .satisfied
    ]
    private static let reactionTermsRegex: NSRegularExpression = {
        let values = (ReactionLabel.allCases.map(\.rawValue) + Array(reactionAliases.keys)).joined(separator: "|")
        return try! NSRegularExpression(pattern: #"\b(?:reaction\s*:\s*(\w+)|("# + values + #")|reactions?|sentiment)\b"#)
    }()

    /// Extract explicit scope tokens before interpreting numeric thresholds.
    /// The quoted span must already be masked so a phrase cannot change filters.
    mutating func extractScope(_ text: inout String) {
        func matches(_ regex: NSRegularExpression) -> [String] {
            let raw = text as NSString
            let range = NSRange(location: 0, length: raw.length)
            let found = regex.matches(in: text, range: range)
            guard !found.isEmpty else { return [] }
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            return found.map { raw.substring(with: $0.range(at: 1)) }
        }
        let roles = matches(Self.roleRegex)
        let sources = matches(Self.sourceRegex)
        let tracks = matches(Self.trackRegex)
        if let raw = roles.first {
            guard roles.count == 1, let parsed = SearchRole(rawValue: raw) else {
                unsupported = "Choose one caption role, buyer, seller or unassigned."
                return
            }
            role = parsed
        }
        if let raw = sources.first {
            guard sources.count == 1, let parsed = SearchAudio(rawValue: raw == "mic" ? "microphone" : raw) else {
                unsupported = "Choose one audio source, app, mic or recording."
                return
            }
            audio = parsed
        }
        if let raw = tracks.first {
            guard tracks.count == 1, let number = Int(raw), number > 0 else {
                unsupported = "Use one positive visual track number."
                return
            }
            track = number
        }
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        if Self.leftoverScopeRegex.firstMatch(in: text, range: fullRange) != nil {
            unsupported = "Use track 2, role:buyer or source:mic. Put spoken words in quotes."
        }
        let ranges = matches(Self.rangeRegex)
        if let raw = ranges.first {
            let bounds = raw.split(whereSeparator: \.isWhitespace)
            guard ranges.count == 1, bounds.count == 3, let start = Self.seconds(String(bounds[0])),
                  let end = Self.seconds(String(bounds[2])), start < end else {
                unsupported = "Choose an increasing time range, for example from 0:05 to 1:20."
                return
            }
            interval = start...end
        } else if Self.partialRangeRegex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil {
            unsupported = "Use both bounds, for example from 5s to 80s."
        }
        simultaneous = Self.simultaneousRegex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    static func seconds(_ token: String) -> Double? {
        let raw = token.hasSuffix("s") ? String(token.dropLast()) : token
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for (i, part) in parts.enumerated() {
            guard let v = Double(part), v.isFinite, v >= 0, (i == 0 || v < 60),
                  (i == parts.count - 1 || v.rounded() == v) else { return nil }
            seconds = 60 * seconds + v
        }
        return seconds.isFinite ? seconds : nil
    }
}

extension CorrelationEngine {
    func unavailable(for query: CorrelationQuery) -> String? {
        guard query.unsupported == nil else { return nil }
        if let source = query.audio, !cues.contains(where: { $0.audio == source }) {
            return "No measured changes or quiet intervals on " + source.label + "."
        }
        if let role = query.role, !cues.contains(where: { $0.role == role }) {
            return "No captions assigned to the " + role.rawValue + " role."
        }
        if let track = query.track, !cues.contains(where: { $0.track == track }) {
            return "No confirmed movement on track " + String(track) + "."
        }
        for kind in query.required where !cues.contains(where: { $0.kind == kind }) {
            return "No recorded " + kind.rawValue.lowercased() + " cues in this session."
        }
        return nil
    }
}

extension CorrelationQuery {
    /// Parse after masking quoted spoken words. Topic values stay local.
    mutating func reactionTerms(_ text: inout String) -> [(Int, Kind)] {
        let original = text
        func extract(_ regex: NSRegularExpression, name: String) -> String? {
            let raw = text as NSString
            let range = NSRange(location: 0, length: raw.length)
            let matches = regex.matches(in: text, range: range)
            guard let first = matches.first else { return nil }
            if matches.count != 1 { unsupported = "Use one " + name + " filter." }
            let value = raw.substring(with: first.range(at: 1))
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            return value
        }
        if text.contains(":") {
            if let topic = extract(Self.topicFilterRegex, name: "topic") {
                reactionTopic = topic.replacingOccurrences(of: "_", with: " ")
            }
            if let evidence = extract(Self.evidenceFilterRegex, name: "evidence") {
                reactionEvidence = ReactionEvidence(rawValue: evidence)
                if reactionEvidence == nil { unsupported = "Choose expressed, tentative or reviewer for evidence." }
            }
            if Self.emptyTopicEvidenceRegex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil {
                unsupported = "Supply a topic or evidence value."
            }
        }
        let hasFilter = text != original
        // All token offsets must refer to the same normalized string.
        extractScope(&text)
        let rawText = text as NSString
        let fullRange = NSRange(location: 0, length: rawText.length)
        let terms = Self.reactionTermsRegex.matches(in: text, range: fullRange)
        var parsed = [(Int, Kind)]()
        for term in terms {
            let index = term.range(at: 1).location == NSNotFound ? 2 : 1
            if term.range(at: index).location != NSNotFound {
                let value = rawText.substring(with: term.range(at: index))
                guard let label = ReactionLabel(rawValue: value) ?? Self.reactionAliases[value] else {
                    unsupported = "Unknown reaction. Try reaction:frustrated."
                    return []
                }
                reactionLabels.append(label)
            } else { reactionLabels.append(nil) }
            parsed.append((term.range.location, .reaction))
        }
        if text.contains(":"), Self.emptyReactionRegex.firstMatch(in: text, range: fullRange) != nil {
            unsupported = "Choose a reaction label after reaction:"
        }
        if parsed.isEmpty, hasFilter {
            parsed.append((0, .reaction))
            reactionLabels = [nil]
        }
        if parsed.count > 2 { unsupported = "Choose one reaction or an ordered pair." }
        return parsed
    }
}
