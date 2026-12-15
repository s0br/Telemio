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

    private static let clauseJoinRegex = try! NSRegularExpression(pattern: #"\b(?:but|and|however|yet)\b"#)
    private static let interestTopics: Set<String> = [
        "trial", "pilot", "demo", "product", "service", "platform", "feature", "integration"
    ]
    private static let speakerPrepositions: Set<Substring> = [
        "in", "with", "about", "by", "at", "over", "for", "regarding", "of", "now", "today", "right"
    ]
    private static let tentativeSubjectVerbs: Set<String> = ["seems", "looks", "sounds"]
    private static let tentativeSubjectLabels: Set<ReactionLabel> = [
        .interested, .enthusiastic, .surprised, .reassured, .overwhelmed, .concerned, .disappointed
    ]

    @inline(__always)
    private static func hasASCII(_ s: String, _ needle: StaticString) -> Bool {
        let nCount = needle.utf8CodeUnitCount
        let hCount = s.utf8.count
        guard hCount >= nCount else { return false }
        let nPtr = needle.utf8Start
        return s.utf8.withContiguousStorageIfAvailable { hBuf -> Bool in
            let first = nPtr[0]
            let limit = hCount - nCount
            var i = 0
            while i <= limit {
                if hBuf[i] == first {
                    var j = 1
                    while j < nCount && hBuf[i &+ j] == nPtr[j] { j &+= 1 }
                    if j == nCount { return true }
                }
                i &+= 1
            }
            return false
        } ?? s.contains(needle.description)
    }

    private static func groups(_ regex: NSRegularExpression, _ text: String) -> [String]? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var out: [String] = []
        out.reserveCapacity(match.numberOfRanges)
        for index in 0..<match.numberOfRanges {
            let r = match.range(at: index)
            out.append(r.location != NSNotFound ? ns.substring(with: r) : "")
        }
        return out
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

    @inline(__always)
    private static func trimPunctuation(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x2E || b == 0x21 { start = utf8.index(after: start) } else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x2E || b == 0x21 { end = prev } else { break }
        }
        if start == utf8.startIndex && end == utf8.endIndex { return text }
        return String(text[start..<end])
    }

    @inline(__always)
    private static func trimSpaces(_ sub: Substring) -> String {
        var start = sub.startIndex
        var end = sub.endIndex
        while start < end && sub[start] == " " { start = sub.index(after: start) }
        while end > start {
            let prev = sub.index(before: end)
            if sub[prev] == " " { end = prev } else { break }
        }
        return String(sub[start..<end])
    }

    @inline(__always)
    private static func normalizeLine(_ raw: String) -> String {
        var text: String
        if raw.utf8.allSatisfy({ $0 < 0x80 }) {
            var out: [UInt8] = []
            out.reserveCapacity(raw.utf8.count)
            var inSpace = true
            for b in raw.utf8 {
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    if !inSpace { out.append(0x20); inSpace = true }
                } else {
                    out.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
                    inSpace = false
                }
            }
            if out.last == 0x20 { out.removeLast() }
            text = String(decoding: out, as: UTF8.self)
        } else {
            text = raw.lowercased().replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        if hasASCII(text, "'") {
            if hasASCII(text, "i'm") { text = text.replacingOccurrences(of: "i'm", with: "i am") }
            if hasASCII(text, "we're") { text = text.replacingOccurrences(of: "we're", with: "we are") }
        }
        return text
    }

    private static func phrase(_ text: String) -> Cue? {
        var value = trimPunctuation(text)
        if hasASCII(value, "'") {
            if hasASCII(value, "i'd love to try ") {
                value = value.replacingOccurrences(of: "i'd love to try ", with: "i love to try ")
            }
            if hasASCII(value, "we'd love to try ") {
                value = value.replacingOccurrences(of: "we'd love to try ", with: "we love to try ")
            }
            if hasASCII(value, "don't understand ") {
                value = value.replacingOccurrences(of: "don't understand ", with: "do not understand ")
            }
        }
        if let (label, topic) = possible[value] {
            return Cue(label: label, topic: topic, source: .tentative)
        }
        let startsIWe = value.hasPrefix("i ") || value.hasPrefix("we ")
        if (startsIWe || value.hasPrefix("my ") || value.hasPrefix("our ")) &&
            (hasASCII(value, "concern") || hasASCII(value, "doubt") || hasASCII(value, "convinced")) {
            if let g = groups(concern, value), let topic = topics[g[2]] {
                let explicit = g[1].contains("concern")
                return Cue(label: explicit ? .concerned : .skeptical, topic: topic,
                           source: explicit ? .expressed : .tentative)
            }
        }
        if startsIWe {
            if (hasASCII(value, "try ") || hasASCII(value, "explore ")),
               let g = groups(interest, value), let topic = topics[g[2]],
               interestTopics.contains(topic) {
                return Cue(label: .interested, topic: topic, source: .tentative)
            }
            if (hasASCII(value, "following") || hasASCII(value, "understand") || hasASCII(value, "fence") ||
                hasASCII(value, "reservations") || hasASCII(value, "unsure") || hasASCII(value, "learn") ||
                hasASCII(value, "fed up")),
               let g = groups(indirect, value), let topic = topics[g[2]] {
                let label: ReactionLabel
                if g[1].contains("following") || g[1].contains("understand") { label = .confused }
                else if g[1].contains("keen") { label = .curious }
                else if g[1].contains("fed up") || g[1].contains("frustrated") { label = .frustrated }
                else { label = .hesitant }
                return Cue(label: label, topic: topic, source: .tentative)
            }
        }
        return nil
    }

    private static func parse(_ clause: String) -> Cue? {
        guard !clause.isEmpty else { return nil }
        if (clause.hasPrefix("i ") || clause.hasPrefix("we ")), let g = groups(speaker, clause) {
            let hedged = g[1] == "might be" || g[1] == "may be"
            var words = g[4].split(separator: " ")
            let anymore = words.last == "anymore" || (words.count >= 2 && words[words.count - 2] == "any" && words[words.count - 1] == "more")
            if anymore { words.removeLast(words.last == "anymore" ? 1 : 2) }
            let resolved = g[2] == "no longer" || (g[2] == "not" && anymore)
            let unsure = g[2] == "not" && g[3] == "sure" && !anymore
            guard g[2].isEmpty || resolved || unsure,
                  !anymore || resolved, !hedged || !resolved,
                  let label = unsure ? ReactionLabel.hesitant : selfDescriptions[g[3]] else { return nil }

            // "Happy to help" and similar courtesies are deliberately excluded.
            if let first = words.first, !speakerPrepositions.contains(first) {
                return nil
            }
            guard words.count <= 12, !words.contains("not"), !words.contains("never") else { return nil }
            var foundTopic: String?
            var multipleTopics = false
            for w in words {
                if let t = topics[String(w)] {
                    if let existing = foundTopic {
                        if existing != t { multipleTopics = true; break }
                    } else {
                        foundTopic = t
                    }
                }
            }
            return Cue(label: label, topic: multipleTopics ? "" : (foundTopic ?? ""),
                       source: (hedged || unsure) ? .tentative : .expressed, resolved: resolved)
        }
        if hasASCII(clause, " is ") || hasASCII(clause, " has been ") || hasASCII(clause, " feels ") ||
            hasASCII(clause, " seems ") || hasASCII(clause, " looks ") || hasASCII(clause, " sounds ") {
            if let g = groups(subject, clause), let topic = topics[g[1]], let label = evaluations[g[4]] {
                let anymore = g[5] == "anymore" || g[5] == "any more"
                let resolved = g[3] == "no longer" || (g[3] == "not" && anymore)
                guard (g[3].isEmpty && !anymore) || resolved else { return nil }
                let tentative = tentativeSubjectVerbs.contains(g[2]) || tentativeSubjectLabels.contains(label)
                return Cue(label: label, topic: topic, source: tentative ? .tentative : .expressed, resolved: resolved)
            }
        }
        return nil
    }

    private static let exclusionSingleWords: Set<Substring> = [
        "if", "unless", "would", "could", "suppose", "imagine", "pretend", "hypothetically",
        "said", "says", "told", "quote", "quoted", "kidding", "joking", "sarcasm", "sarcastic"
    ]

    /// Pure-Swift exact equivalent of `exclusion` regex on pure ASCII strings.
    @inline(__always)
    private static func isExcluded(_ text: String) -> Bool {
        if !text.utf8.allSatisfy({ $0 < 0x80 }) {
            let ns = text as NSString
            return exclusion.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
        }
        let utf8 = text.utf8
        // Check forbidden ASCII punctuation: ' " ?
        for b in utf8 {
            if b == 39 || b == 34 || b == 63 { return true }
        }
        // Check `/s\b` and word-bounded single/two-word exclusion terms.
        var i = utf8.startIndex
        let end = utf8.endIndex
        var prevWord: Substring = ""
        var prevHadSingleSpace = false
        while i < end {
            var gapCount = 0
            var singleSpace = false
            while i < end {
                let u = utf8[i]
                let isWord = (u >= 97 && u <= 122) || (u >= 48 && u <= 57) || u == 95
                if isWord { break }
                if u == 47 /* '/' */ {
                    let next1 = utf8.index(after: i)
                    if next1 < end && utf8[next1] == 115 /* 's' */ {
                        let next2 = utf8.index(after: next1)
                        if next2 == end { return true }
                        let u2 = utf8[next2]
                        let w2 = (u2 >= 97 && u2 <= 122) || (u2 >= 48 && u2 <= 57) || u2 == 95
                        if !w2 { return true }
                    }
                }
                if gapCount == 0 && u == 0x20 { singleSpace = true } else { singleSpace = false }
                gapCount &+= 1
                i = utf8.index(after: i)
            }
            if i == end { break }
            let wStart = i
            while i < end {
                let u = utf8[i]
                let isWord = (u >= 97 && u <= 122) || (u >= 48 && u <= 57) || u == 95
                if !isWord { break }
                i = utf8.index(after: i)
            }
            let word = text[wStart..<i]
            if exclusionSingleWords.contains(word) { return true }
            if prevHadSingleSpace && singleSpace {
                if (prevWord == "yeah" && word == "right") ||
                    (prevWord == "as" && word == "if") ||
                    (prevWord == "maybe" && word == "not") ||
                    (prevWord == "or" && word == "not") ||
                    (prevWord == "just" && word == "joking") ||
                    (prevWord == "not" && word == "really") {
                    return true
                }
            }
            prevWord = word
            prevHadSingleSpace = true
        }
        return false
    }

    /// Splits a normalized lowercase string into clauses at `[.!;, ]`-like delimiters and
    /// word-bounded `but`/`and`/`however`/`yet`, matching `clauseJoinRegex` + `[.!;, ]` split identically.
    private static func forEachClause(in text: String, _ body: (String) -> Void) {
        if !text.utf8.allSatisfy({ $0 < 0x80 }) {
            let ns = text as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            let splitSource = clauseJoinRegex.stringByReplacingMatches(in: text, range: fullRange, withTemplate: ";")
            for part in splitSource.split(whereSeparator: { $0 == "." || $0 == "!" || $0 == ";" || $0 == "," }) {
                body(trimSpaces(part))
            }
            return
        }
        let utf8 = text.utf8
        let end = utf8.endIndex
        var segStart = utf8.startIndex
        var i = segStart

        @inline(__always)
        func emitSegment(to segEnd: String.Index) {
            var s = segStart
            var e = segEnd
            while s < e && utf8[s] == 0x20 { s = utf8.index(after: s) }
            while e > s {
                let p = utf8.index(before: e)
                if utf8[p] == 0x20 { e = p } else { break }
            }
            if s < e { body(String(text[s..<e])) }
        }

        while i < end {
            let u = utf8[i]
            if u == 46 || u == 33 || u == 59 || u == 44 { // . ! ; ,
                emitSegment(to: i)
                i = utf8.index(after: i)
                segStart = i
                continue
            }
            let isWord = (u >= 97 && u <= 122) || (u >= 48 && u <= 57) || u == 95
            if isWord {
                let wStart = i
                while i < end {
                    let c = utf8[i]
                    if !((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95) { break }
                    i = utf8.index(after: i)
                }
                let word = text[wStart..<i]
                if word == "and" || word == "but" || word == "however" || word == "yet" {
                    emitSegment(to: wStart)
                    segStart = i
                }
            } else {
                i = utf8.index(after: i)
            }
        }
        emitSegment(to: end)
    }

    static func events(in lines: [TranscriptLine]) -> [ReactionEvent] {
        var result = [ReactionEvent]()
        var seen = Set<String>()
        for line in lines {
            guard line.start.isFinite, line.start >= 0, line.end.isFinite, line.end > line.start,
                  !line.text.isEmpty, line.text.utf8.count <= 2048 else { continue }
            let text = normalizeLine(line.text)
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
            guard !isExcluded(text) else { continue }
            var cachedAnchor: SalesAnchor?
            forEachClause(in: text) { clause in
                guard let cue = parse(clause) else { return }
                let anchor = cachedAnchor ?? {
                    let a = SalesAnchor(line)
                    cachedAnchor = a
                    return a
                }()
                let id = ReactionEvent.key(anchor, label: cue.label, topic: cue.topic, resolved: cue.resolved)
                guard seen.insert(id).inserted else { return }
                result.append(ReactionEvent(id: id, start: line.start, end: line.end,
                                            label: cue.label, topic: cue.topic, evidence: cue.source,
                                            anchor: anchor, resolved: cue.resolved))
            }
        }
        return result
    }
}
