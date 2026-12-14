import Foundation

/// Local prompts about the shape of a completed exchange. The anchor is
/// always the buyer's own caption, including their last turn for an invitation.
struct ConversationNudge: Equatable, Sendable {
    enum Kind: String, Sendable { case recurring, unanswered, checkIn }
    let kind: Kind
    let line: TranscriptLine
    let title: String
    let reason: String
    let question: String

    fileprivate struct Turn {
        let line: TranscriptLine
        let id: String
        let seller: Bool

        var text: String {
            line.text.lowercased().replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    static func choose(lines: [TranscriptLine], sellers: Set<String>, buyers: Set<String>,
                       at now: Double) -> Self? {
        guard now.isFinite, now >= 0, !buyers.isEmpty, !Task.isCancelled else { return nil }
        let team = Set(sellers.compactMap(speakerID)), clients = Set(buyers.compactMap(speakerID))
        guard !clients.isEmpty else { return nil }
        var recent = [TranscriptLine]()
        for line in lines where line.start.isFinite && line.start >= 0 && line.end.isFinite &&
                line.end > line.start && line.end <= now && now - line.end <= 150 {
            // CoachStream supplies at most 80 turns. Abstain on abnormal density.
            guard recent.count < 120, !Task.isCancelled else { return nil }
            recent.append(line)
        }
        recent.sort { $0.start < $1.start }

        // A gap, disputed label, blank caption or overlapping revision breaks
        // continuity for both topic matching and participation counts.
        var turns = [Turn]()
        var end = -Double.infinity
        for (i, line) in recent.enumerated() {
            if line.start - end > 30 { turns.removeAll(keepingCapacity: true) }
            defer { end = max(end, line.end) }
            guard line.start >= end, i + 1 == recent.count || recent[i + 1].start >= line.end,
                  line.text.utf8.count <= 4096, !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let id = speakerID(line.speaker), team.contains(id) != clients.contains(id),
                  id != "buyer" || clients == ["buyer"], (id != "me" && id != "seller") || team.contains(id) else {
                turns.removeAll(keepingCapacity: true)
                continue
            }
            turns.append(Turn(line: line, id: id, seller: team.contains(id)))
        }
        guard let last = turns.last, now - last.line.end <= 18,
              let i = turns.lastIndex(where: { !$0.seller }), !Task.isCancelled else { return nil }
        let buyer = turns[i]
        if now - buyer.line.end <= 18, let current = issue(buyer) {
            let subject = current.topic.rawValue
            if last.seller {
                guard current.direct, i == turns.count - 2, pivot(last, awayFrom: current.topic) else { return nil }
                return Self(kind: .unanswered, line: buyer.line, title: "Come back to \(subject)",
                            reason: "The topic shifted just after a buyer asked about \(subject).",
                            question: "Can I go back to your question about \(subject)?")
            }
            guard let j = turns[..<i].lastIndex(where: { !$0.seller }),
                  turns[j].id == buyer.id, buyer.line.end - turns[j].line.end <= 60 else { return nil }
            if i == j + 1 {
                // Adjacent fragments and nearby verbatim repeats may be caption artifacts.
                let gap = buyer.line.start - turns[j].line.end
                guard gap >= 2, gap >= 8 || buyer.text != turns[j].text else { return nil }
            } else {
                guard i == j + 2, pivot(turns[j + 1], awayFrom: current.topic) else { return nil }
            }
            guard issue(turns[j])?.topic == current.topic else { return nil }
            return Self(kind: .recurring, line: buyer.line, title: "Come back to \(subject)",
                        reason: buyer.id == "buyer" ? "Two buyer turns raised \(subject)." :
                            "The same buyer raised \(subject) twice.", question: current.topic.followUp)
        }
        guard clients.count > 1 else { return nil }
        let text = last.text
        guard !text.contains("?"), !direct.matches(text), !optOut.matches(text), !deferQuestion.matches(text) else { return nil }
        return invitation(turns, at: now)
    }

    /// Confirmed live quotes have the roles Buyer and Me. Neither is a name.
    private static func speakerID(_ speaker: String) -> String? {
        guard speaker.utf8.count <= 128 else { return nil }
        let id = speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let first = id.split(whereSeparator: { !$0.isLetter }).first else { return nil }
        switch first {
        case "unknown", "observer", "unassigned", "unidentified", "unnamed", "anonymous", "speaker",
             "participant", "attendee", "guest", "host", "remote", "local", "caption", "live", "other",
             "client", "customer", "agent", "caller", "self", "presenter", "moderator", "interviewer",
             "candidate", "track", "person", "system", "channel", "none", "na": return nil
        case "buyer", "me", "seller": return id == first ? id : nil
        default: return id == "n/a" ? nil : id
        }
    }
}

private extension ConversationNudge {
    enum Topic: String {
        case pricing, security, rollout, integrations, approval, timing, trials
        case demo = "the demo"

        var followUp: String {
            switch self {
            case .pricing: "Which part of the cost should we look at together?"
            case .security: "Which security requirement should we check first?"
            case .rollout: "Which part of the rollout should we revisit?"
            case .integrations: "Which connection would you like to walk through?"
            case .approval: "Which part of the approval process needs a closer look?"
            case .timing: "Which dates should we check together?"
            case .trials: "What would you like to clarify about a trial?"
            case .demo: "What would you like to see in the demo?"
            }
        }

        static func matches(_ text: String) -> Set<Self> {
            var result = Set<Self>()
            for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                switch word {
                case "cost", "costs", "price", "prices", "pricing", "budget", "discount", "fee", "fees",
                     "expensive", "pricey", "costly", "afford", "affordable", "quote", "funding": result.insert(.pricing)
                case "security", "privacy", "encryption", "compliance", "sso", "soc2", "hipaa", "gdpr": result.insert(.security)
                case "implementation", "setup", "migration", "rollout", "deployment", "onboarding": result.insert(.rollout)
                case "integration", "integrations", "integrate": result.insert(.integrations)
                case "approval", "approve", "approves", "signoff", "procurement": result.insert(.approval)
                case "timing", "timeline", "deadline", "renewal": result.insert(.timing)
                case "pilot", "trial": result.insert(.trials)
                case "demo": result.insert(.demo)
                default: break
                }
            }
            if text.contains("soc 2") { result.insert(.security) }
            if text.contains("sign off") || text.contains("sign-off") { result.insert(.approval) }
            if text.contains("per seat") || text.contains("per user") { result.insert(.pricing) }
            return result
        }
    }

    static func issue(_ turn: Turn) -> (topic: Topic, direct: Bool)? {
        let text = turn.text
        guard !text.contains(where: { "\"“”«»".contains($0) }), !exclude.matches(text) else { return nil }
        let topics = Topic.matches(text)
        guard var topic = topics.first else { return nil }
        // Setup fees and the cost of a trial are price questions. With
        // multiple independent subjects there is no safe single reminder.
        if topics.count > 1 {
            guard topics.count == 2, topics.contains(.pricing), priceQuestion.matches(text),
                  !text.contains(" and "), !text.contains(" or ") else { return nil }
            topic = .pricing
        }
        if direct.matches(text) {
            guard !deferQuestion.matches(text) else { return nil }
            return (topic, true)
        }
        guard !text.contains("?") else { return nil }
        // Reuse the existing objection grammar. Bare mentions and requests
        // for a later conversation are not evidence of a recurring problem.
        let cue = SalesIntelligence.analyze([turn.line], sellers: [], buyers: [], through: turn.line.end).first
        guard cue?.kind == .pricing || cue?.kind == .blocker ||
                (cue == nil && stillOpen.matches(text)) else { return nil }
        return (topic, false)
    }

    /// Require a clear seller transition. Even a short reply, acknowledgement
    /// or possible answer is a reason to withhold the reminder.
    static func pivot(_ turn: Turn, awayFrom topic: Topic) -> Bool {
        let text = turn.text
        let subjects = Topic.matches(text)
        return (transition.matches(text) || (!subjects.isEmpty && changeSubject.matches(text))) &&
            !exclude.matches(text) && !subjects.contains(topic) &&
            !text.contains(where: { $0.isNumber || "\"“”«»$€£?".contains($0) })
    }

    static let exclude = NSRegularExpression(fixed:
        #"\b(?:if|imagine|hypothetical(?:ly)?|for example|suppose|said|says|saying|asked|asks|told|mentioned|claimed|reported|"# +
        #"already|no longer|resolved|answered|never mind|later|postpone|hold off|wait|skip|revisit next|not now|"# +
        #"how much time|all set|no worries|just kidding|that's fine)\b|[?!.;]\s+\S"#)
    static let priceQuestion = NSRegularExpression(fixed: #"\b(?:how much|costs?|price|fees?|per seat|per user)\b"#)
    static let direct = NSRegularExpression(fixed:
        #"^(?:how|what|what's|why|when|who|where|which|can|could|would|will|do|does|is|are)\s+\S+\s+[^?]+\??$"#)
    static let deferQuestion = NSRegularExpression(fixed:
        #"\b(?:defer|move on|pause|drop|park|table|stop|change the subject|next (?:week|month|quarter|year))\b"#)
    static let stillOpen = NSRegularExpression(fixed:
        #"\b(?:is|are|remains?) still (?:too high|too expensive|a (?:concern|problem|blocker)|an issue)\b"#)
    static let transition = NSRegularExpression(fixed:
        #"^(?:let's (?:move (?:on|to)|switch (?:gears|topics|to)|change the subject)|moving on|next (?:topic|item|slide)|on another note)\b"#)
    static let changeSubject = NSRegularExpression(fixed:
        #"^(?:let's (?:look at|talk about|turn to)|back to)\b"#)
}

private extension ConversationNudge {
    /// Compare changes of speaker, so splitting one utterance across captions
    /// cannot create a pattern of participation. Silence alone never qualifies.
    static func invitation(_ turns: [Turn], at time: Double) -> Self? {
        var exchanges = [Turn]()
        for turn in turns {
            if exchanges.last?.id == turn.id { exchanges.removeLast() }
            exchanges.append(turn)
        }
        guard exchanges.count >= 7, let latest = exchanges.last else { return nil }
        let recent = exchanges.suffix(4)
        guard recent.contains(where: \.seller), recent.contains(where: { !$0.seller }) else { return nil }
        var seen = Set(recent.map(\.id))
        var candidate: Turn?
        for i in exchanges.indices.dropLast(4).reversed() {
            let turn = exchanges[i]
            let gap = latest.line.end - turn.line.end
            if time - turn.line.end > 90 { break }
            guard !turn.seller, seen.insert(turn.id).inserted, gap >= 35,
                  exchanges[..<i].suffix(4).contains(where: { $0.id == turn.id && turn.line.end - $0.line.end <= 60 }),
                  turn.id != "buyer", turn.id != "seller",
                  turn.id.count <= 32, turn.id.allSatisfy({ $0.isLetter || " ’'-".contains($0) }),
                  !optOut.matches(turn.text) else { continue }
            guard candidate == nil else { return nil }
            candidate = turn
        }
        guard let candidate, let first = candidate.id.split(whereSeparator: { !$0.isLetter }).first else { return nil }
        // Suppress a repeated invitation or a captioned request to sit out.
        for turn in turns where turn.line.end > candidate.line.end - 60 {
            if turn.id == candidate.id && optOut.matches(turn.text) { return nil }
            if turn.line.start >= candidate.line.end &&
                turn.text.split(whereSeparator: { !$0.isLetter }).contains(first) { return nil }
        }
        let name = candidate.line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(kind: .checkIn, line: candidate.line, title: "Invite \(name) to weigh in",
                    reason: "\(name) spoke earlier. Others took the last four turns.",
                    question: "\(name), is there anything you’d like to add?")
    }

    static let optOut = NSRegularExpression(fixed:
        #"\b(?:pass|leave|drop|jump off|signing off|goodbye|bye|nothing (?:else )?to add|just listen|just listening|stay quiet|have to go|need to go|hold off|not now|sit (?:this )?out|step away)\b"#)
}

private extension NSRegularExpression {
    convenience init(fixed pattern: String) { try! self.init(pattern: pattern) }

    func matches(_ text: String) -> Bool {
        firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
