import Foundation

/// Intentionally conservative caption-only grammar. No speaker name, face, role,
/// pitch or motion is a predicate. One unsupported turn simply contributes no cue.
enum ReactionExtractor {
    private static let selfDescriptions: [String: ReactionLabel] = [
        "frustrated": .frustrated, "bored": .bored, "interested": .interested,
        "annoyed": .annoyed, "irritated": .annoyed, "happy": .happy, "pleased": .happy,
        "curious": .curious, "enthusiastic": .enthusiastic, "excited": .enthusiastic,
        "hesitant": .hesitant, "reluctant": .hesitant, "confused": .confused, "puzzled": .confused,
        "concerned": .concerned, "worried": .concerned, "skeptical": .skeptical,
        "sceptical": .skeptical, "surprised": .surprised, "disappointed": .disappointed,
        "overwhelmed": .overwhelmed, "reassured": .reassured, "relieved": .relieved,
        "hopeful": .hopeful, "optimistic": .hopeful, "confident": .confident,
        "impatient": .impatient, "satisfied": .satisfied
    ]

    /// These describe the subject of a stated opinion. They cannot establish
    /// anything about the speaker's internal state.
    private static let evaluations: [String: ReactionLabel] = [
        "frustrating": .frustrated, "boring": .bored, "annoying": .annoyed,
        "confusing": .confused, "interesting": .interested, "exciting": .enthusiastic,
        "concerning": .concerned, "worrying": .concerned, "surprising": .surprised,
        "disappointing": .disappointed, "overwhelming": .overwhelmed, "reassuring": .reassured
    ]

    /// Never turn arbitrary transcript fragments into automatically saved topics.
    private static let topics: [String: String] = [
        "setup":"setup", "installation":"setup", "onboarding":"onboarding",
        "budget":"budget", "price":"pricing", "prices":"pricing", "pricing":"pricing",
        "fees":"pricing", "cost":"pricing", "costs":"pricing", "support":"support",
        "demo":"demo", "demonstration":"demo", "trial":"trial", "pilot":"pilot",
        "billing":"billing", "invoice":"billing", "deployment":"deployment",
        "timing":"timing", "timeline":"timeline", "deadline":"deadline",
        "contract":"contract", "agreement":"agreement", "proposal":"proposal",
        "rollout":"rollout", "implementation":"implementation", "security":"security",
        "integration":"integration", "integrations":"integration", "product":"product",
        "service":"service", "training":"training", "workflow":"workflow",
        "process":"process", "plan":"plan", "delay":"delay", "delays":"delay",
        "feature":"feature", "features":"feature", "meeting":"meeting",
        "presentation":"presentation", "delivery":"delivery", "platform":"platform",
        "roi":"ROI", "migration":"migration", "cancellation":"cancellation",
        "approval":"approval", "renewal":"renewal", "discount":"discount", "terms":"terms",
        "risk":"risk", "privacy":"privacy", "data":"data", "results":"results", "adoption":"adoption"
    ]

    static func topic(in text: String) -> String {
        let names = Set(text.lowercased().split { !$0.isLetter }.compactMap { topics[String($0)] })
        return names.count == 1 ? names.first! : ""
    }

    private static let exclusion = try! NSRegularExpression(pattern:
        #"\b(?:if|unless|would|could|suppose|imagine|pretend|hypothetically|said|says|told|quoted?|kidding|joking|sarcasm|sarcastic|yeah right|as if|maybe not|or not|just joking|not really)\b|/s\b|['"“”‘«»?🙄]"#)

    private static let speaker = try! NSRegularExpression(pattern:
        #"^(?:i|we) (am feeling|are feeling|feel|am|are|might be|may be|have been) (?:(not|no longer) )?(?:(?:really|very|quite|pretty|so|still|a bit|a little|slightly|somewhat|extremely|super|particularly|especially|now|actually) ){0,2}([a-z]+)(?: (.*))?$"#)
    private static let subject = try! NSRegularExpression(pattern:
        #"^(?:(?:my|our|this|that|the|your) )?([a-z]+) (is|has been|feels|seems|looks|sounds) (?:(not|no longer) )?(?:(?:really|very|quite|pretty|so|a bit|a little|too) )?([a-z]+)(?: (anymore|any more|now))?$"#)

    private static func groups(_ regex: NSRegularExpression, _ text: String) -> [String]? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            guard let range = Range(match.range(at: index), in: text) else { return "" }
            return String(text[range])
        }
    }

    private struct Cue {
        var label: ReactionLabel
        var topic: String
        var source: ReactionEvidence = .expressed
        var resolved: Bool = false
    }

    // First-person phrases with a narrow object list. Do not generalize “I'd
    // love to help” or a routine sales request into a positive reaction.
    private static let interest = try! NSRegularExpression(pattern:
        #"^(?:i|we) (love to try|want to try|want to explore|am keen to try|are keen to try) (?:a |the |your |this )?([a-z]+)$"#)
    private static let indirect = try! NSRegularExpression(pattern:
        #"^(?:i|we) (am not following|are not following|do not understand|am on the fence about|are on the fence about|have reservations about|am unsure about|are unsure about|am keen to learn about|are keen to learn about|am fed up with|are fed up with) (?:the |your |this )?([a-z]+)$"#)

    private static let concern = try! NSRegularExpression(pattern:
        #"^(i have concerns about|we have concerns about|my concern is|our concern is|i have doubts about|we have doubts about|i am not convinced about|we are not convinced about) (?:the |your |this )?([a-z]+)$"#)
    // Match whole turns. A price comparison, for example, can be a factual
    // observation. Keep it tentative and never count it as a refusal.
    private static let possible: [String: (ReactionLabel, String)] = [
        "that's outside our budget": (.concerned, "budget"),
        "that is outside our budget": (.concerned, "budget"),
        "that's more than we budgeted": (.concerned, "budget"),
        "that price is higher than we expected": (.surprised, "pricing"),
        "that puts my mind at ease": (.reassured, ""),
        "that's a lot to take in": (.overwhelmed, ""),
        "that is a lot to take in": (.overwhelmed, ""),
        "we were expecting more from the demo": (.disappointed, "demo")
    ]

    private static func phrase(_ text: String) -> Cue? {
        let value = text.trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
            .replacingOccurrences(of: "i'd love to try ", with: "i love to try ")
            .replacingOccurrences(of: "we'd love to try ", with: "we love to try ")
            .replacingOccurrences(of: "don't understand ", with: "do not understand ")
        if let (label, topic) = possible[value] {
            return Cue(label: label, topic: topic, source: .tentative)
        }
        if let g = groups(concern, value), let topic = topics[g[2]] {
            let explicit = g[1].contains("concern")
            return Cue(label: explicit ? .concerned : .skeptical, topic: topic,
                       source: explicit ? .expressed : .tentative)
        }
        if let g = groups(interest, value), let topic = topics[g[2]],
           ["trial", "pilot", "demo", "product", "service", "platform", "feature", "integration"].contains(topic) {
            return Cue(label: .interested, topic: topic, source: .tentative)
        }
        if let g = groups(indirect, value), let topic = topics[g[2]] {
            let label: ReactionLabel
            if g[1].contains("following") || g[1].contains("understand") { label = .confused }
            else if g[1].contains("keen") { label = .curious }
            else if g[1].contains("fed up") || g[1].contains("frustrated") { label = .frustrated }
            else { label = .hesitant }
            return Cue(label: label, topic: topic, source: .tentative)
        }
        return nil
    }

    private static func parse(_ clause: String) -> Cue? {
        if let g = groups(speaker, clause) {
            let hedged = g[1] == "might be" || g[1] == "may be"
            var words = g[4].split(separator: " ").map(String.init)
            let anymore = words.last == "anymore" || words.suffix(2).elementsEqual(["any", "more"])
            if anymore { words.removeLast(words.last == "anymore" ? 1 : 2) }
            let resolved = g[2] == "no longer" || (g[2] == "not" && anymore)
            let unsure = g[2] == "not" && g[3] == "sure" && !anymore
            guard g[2].isEmpty || resolved || unsure,
                  !anymore || resolved, !hedged || !resolved,
                  let label = unsure ? ReactionLabel.hesitant : selfDescriptions[g[3]] else { return nil }

            // "Happy to help" and similar courtesies are deliberately excluded.
            if let first = words.first,
               !["in", "with", "about", "by", "at", "over", "for", "regarding", "of", "now", "today", "right"].contains(first) {
                return nil
            }
            guard words.count <= 12, !words.contains("not"), !words.contains("never") else { return nil }
            let named = Set(words.compactMap { topics[$0] })
            return Cue(label: label, topic: named.count == 1 ? named.first! : "",
                       source: (hedged || unsure) ? .tentative : .expressed, resolved: resolved)
        }
        if let g = groups(subject, clause), let topic = topics[g[1]], let label = evaluations[g[4]] {
            let anymore = g[5] == "anymore" || g[5] == "any more"
            let resolved = g[3] == "no longer" || (g[3] == "not" && anymore)
            guard (g[3].isEmpty && !anymore) || resolved else { return nil }
            let tentative = ["seems","looks","sounds"].contains(g[2]) || [.interested, .enthusiastic, .surprised, .reassured, .overwhelmed, .concerned, .disappointed].contains(label)
            return Cue(label: label, topic: topic, source: tentative ? .tentative : .expressed, resolved: resolved)
        }
        return nil
    }

    static func events(in lines: [TranscriptLine]) -> [ReactionEvent] {
        var result = [ReactionEvent]()
        var seen = Set<String>()
        for line in lines {
            guard line.start.isFinite, line.start >= 0, line.end.isFinite, line.end > line.start,
                  !line.text.isEmpty, line.text.utf8.count <= 2048 else { continue }
            let text = line.text.lowercased().replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "i'm", with: "i am")
                .replacingOccurrences(of: "we're", with: "we are")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if let cue = phrase(text) {
                let anchor = SalesAnchor(line)
                let id = ReactionEvent.key(anchor, label: cue.label, topic: cue.topic, resolved: false)
                if seen.insert(id).inserted {
                    result.append(ReactionEvent(id: id, start: line.start, end: line.end,
                                                label: cue.label, topic: cue.topic, evidence: cue.source, anchor: anchor))
                }
                continue
            }
            // Avoid treating reported, negated or conditional subclauses as
            // independent statements. Ambiguous turns are left for review.
            guard exclusion.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil else { continue }
            let clauses = text.replacingOccurrences(of: #"\b(?:but|and|however|yet)\b"#, with: ";", options: .regularExpression)
                .components(separatedBy: CharacterSet(charactersIn: ".!;,"))
            for part in clauses {
                guard let cue = parse(part.trimmingCharacters(in: .whitespaces)) else { continue }
                let anchor = SalesAnchor(line)
                let id = ReactionEvent.key(anchor, label: cue.label, topic: cue.topic, resolved: cue.resolved)
                guard seen.insert(id).inserted else { continue }
                result.append(ReactionEvent(id: id, start: line.start, end: line.end,
                                            label: cue.label, topic: cue.topic, evidence: cue.source,
                                            anchor: anchor, resolved: cue.resolved))
            }
        }
        return result
    }
}
