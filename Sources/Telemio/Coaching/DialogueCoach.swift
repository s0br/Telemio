import Foundation

/// Question wording is chosen on this device. Only completed, replayable
/// turns from the current recording can enter this evidence list.
enum DialogueCoach {
    struct Advice: Equatable, Sendable {
        let question: String
        let reason: String
        let evidence: [TranscriptLine]

        static let unavailable = Advice(question: "", reason: "Check the current turn.", evidence: [])
    }

    /// Prepare once for a given review history, away from the delivery path.
    /// Use the same deduplication, conflict and mixed-vote rules as Compare calls.
    /// A category can switch wording only if at least three distinct meetings
    /// marked it unhelpful and those meetings account for 75% or more of votes.
    static func preferences(history: [Review]) -> Set<SalesIntelligence.Kind> {
        guard history.count >= 3 else { return [] }
        let report = MeetingLearning(history, topic: .objection)
        return Set(report.feedback.compactMap { group in
            let negative = group.unhelpful
            return negative >= 3 && negative * 4 >= group.samples.count * 3 ? group.kind : nil
        })
    }

    static func advise(cue: SalesIntelligence.Cue, cues: [SalesIntelligence.Cue], lines: [TranscriptLine],
                       sellers: Set<String>, buyers: Set<String>, goal: String?, history: [Review],
                       through time: Double) -> Advice {
        advise(cue: cue, cues: cues, lines: lines, sellers: sellers, buyers: buyers, goal: goal,
               preferences: preferences(history: history), through: time)
    }

    private static func objective(_ goal: String?) -> GoalRule? {
        guard let goal else { return nil }
        let key = goal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Do not extrapolate a custom goal from a single word in a longer instruction.
        switch key {
        case "pilot", "trial", "start a trial", "small pilot", "proof of concept": return .pilot
        case "budget", "pricing": return .budget
        case "decision", "approval": return .decision
        case "next step", "next steps": return .nextStep
        default: return GoalRule.allCases.first { $0.rawValue.lowercased() == key }
        }
    }

    /// Keep the spoken question short. A request to pause takes precedence
    /// over the seller's objective. No raw transcript text goes on the overlay.
    private static func wording(for cue: SalesIntelligence.Cue, goal: GoalRule?,
                                context: Context, alternate: Bool) -> (String, GoalRule?) {
        let repeated = !context.earlier.isEmpty
        let followUp = context.reply != nil
        let normal: String
        let other: String
        switch (goal, cue.kind) {
        case (.pilot, .pricing) where context.outcome != nil:
            normal = followUp
                ? "Would it help to price a smaller pilot focused on the outcome you raised?"
                : "What would a pilot need to show on that earlier measure to justify the cost?"
            other = "If we tested just that outcome, what would be a reasonable pilot budget?"
        case (.pilot, .pricing) where repeated:
            normal = followUp
                ? "Would changing the scope of a pilot help, or is the timing of the spend the issue?"
                : "Could we pause on price and work out the smallest useful pilot?"
            other = "What would you leave out of a pilot to keep the cost manageable?"
        case (.budget, .pricing) where repeated:
            normal = "Is the issue the total cost, the timing of the spend, or something else?"
            other = "What tradeoff, if any, would help us stay within budget?"
        case (.decision, .pricing) where repeated:
            normal = "Which cost would you need to clarify before you could make a decision?"
            other = "Would a decision be easier with a lower-cost option, or should we pause?"
        case (.nextStep, .pricing) where repeated:
            normal = "Would comparing two scopes be a useful next step, or should we pause?"
            other = "Should our next step be about the scope, the timing, or something else?"
        case (.pilot, .blocker) where repeated:
            normal = "Should we pause the pilot discussion until we can check that requirement?"
            other = "What would settle this question before we revisit the pilot?"
        case (.pilot, .pricing):
            normal = "What would a smaller pilot need to include to fit your budget?"
            other = "Would it help to compare the cost of a limited pilot with a full rollout?"
        case (.pilot, .blocker):
            normal = "What would we need to clear before you could consider a pilot?"
            other = "Who could help us check whether this pilot would meet that requirement?"
        case (.pilot, .value), (.pilot, .discovery):
            normal = "What result would make a pilot worth your time?"
            other = "If we ran a pilot, what would you compare the results against?"
        case (.pilot, .evaluation), (.pilot, .nextStep), (.pilot, .timing):
            normal = "If the pilot makes sense, who could start it and when?"
            other = "What would need to happen before you could put a pilot on the calendar?"
        case (.pilot, .authority):
            normal = "Who would approve a pilot, and what would they need to see?"
            other = "Would it be useful to involve the person who can authorize a small pilot?"
        case (.budget, .pricing):
            normal = "What budget range, if any, would make this workable?"
            other = "Would you rather adjust scope or revisit the timing of the spend?"
        case (.budget, .value), (.budget, .evaluation):
            normal = "How would you weigh that outcome against the cost?"
            other = "What level of investment could you justify for that result?"
        case (.budget, .authority):
            normal = "Who can confirm whether funds are available?"
            other = "What would a funding request need to cover?"
        case (.decision, .pricing):
            normal = "What would need to change in the quote before you could decide?"
            other = "Would a breakdown of the tradeoffs help you decide?"
        case (.decision, .authority), (.decision, .blocker), (.decision, .comparison):
            normal = "What does the decision depend on, and who can confirm that?"
            other = "What is the most important question to settle before deciding?"
        case (.nextStep, .pricing):
            normal = "Would a revised quote help, and when should we review it?"
            other = "Should we work out a lower-cost option together or leave it here?"
        case (.nextStep, .blocker), (.nextStep, .authority):
            normal = "Who could help resolve this, and when should we check back?"
            other = "What would be a useful next step on this issue?"
        default:
            if alternate { return (alternative(cue.kind), nil) }
            if repeated {
                if cue.kind == .pricing {
                    return (followUp ? "Which part of the cost is still hardest to justify?"
                                     : "Could we pause to unpack what matters most about the cost?", nil)
                }
                if cue.kind == .blocker { return ("What would address the concern you raised earlier?", nil) }
            }
            return (cue.question, nil)
        }
        return (alternate ? other : normal, goal)
    }

    private static func alternative(_ kind: SalesIntelligence.Kind) -> String {
        switch kind {
        case .pricing: "Which part of the cost should we look at first?"
        case .blocker: "What would remove this obstacle, if anything?"
        case .evaluation: "What would convince you to continue or stop after the test?"
        case .comparison: "Which tradeoff would change your choice?"
        case .authority: "How does a proposal like this get reviewed on your side?"
        case .implementation: "What would a smooth first week look like for your team?"
        case .clarification: "Would an example from your workflow make this clearer?"
        case .deferral: "Should we leave it here for now?"
        case .nextStep: "What would be useful to have in hand before we talk again?"
        case .discovery: "Could you walk me through the last time that happened?"
        case .value: "How do you measure that today?"
        case .timing: "How much flexibility do you have around that date?"
        }
    }
}

private extension DialogueCoach {
    typealias Cue = SalesIntelligence.Cue

    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    static func isBlankText(_ s: String) -> Bool {
        var hasNonASCII = false
        for b in s.utf8 {
            if b >= 0x80 { hasNonASCII = true; break }
            if !isASCIIWhitespace(b) { return false }
        }
        return hasNonASCII ? s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : true
    }

    static func participant(_ speaker: String) -> String? {
        if speaker.isEmpty { return nil }
        var hasNonASCII = false
        for b in speaker.utf8 where b >= 0x80 { hasNonASCII = true; break }
        let name: String
        if hasNonASCII {
            name = speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } else {
            let utf8 = speaker.utf8
            var start = utf8.startIndex
            var end = utf8.endIndex
            while start < end && isASCIIWhitespace(utf8[start]) { start = utf8.index(after: start) }
            while end > start {
                let prev = utf8.index(before: end)
                if isASCIIWhitespace(utf8[prev]) { end = prev } else { break }
            }
            if start == end { return nil }
            var buf: [UInt8] = []
            buf.reserveCapacity(utf8.distance(from: start, to: end))
            var idx = start
            while idx < end {
                let b = utf8[idx]
                buf.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
                idx = utf8.index(after: idx)
            }
            name = String(decoding: buf, as: UTF8.self)
        }
        switch name {
        case "", "unknown", "speaker", "unassigned", "unknown speaker", "observer", "unidentified": return nil
        default: return name
        }
    }

    /// Turns are normally already bounded by CoachStream. Check timestamps,
    /// uniqueness, revisions and ownership again before linking any context.
    struct Exchange {
        let turns: [TranscriptLine]
        let index: Int
        let sellerIDs: Set<String>
        let buyer: String?
        let ideas: [Double: [Cue]]
        let ambiguous: Set<Int>

        init?(cue: Cue, cues: [Cue], lines: [TranscriptLine], sellers: Set<String>,
              buyers: Set<String>, time: Double) {
            guard time.isFinite, (0...18).contains(time - cue.line.end) else { return nil }
            let team = Set(sellers.compactMap(participant))
            let customers = Set(buyers.compactMap(participant))
            let name = participant(cue.line.speaker)
            if let name, team.contains(name) { return nil }
            buyer = name.flatMap { customers.contains($0) ? $0 : nil }
            sellerIDs = team.subtracting(customers)
            var filtered: [TranscriptLine] = []
            filtered.reserveCapacity(lines.count)
            let minEnd = cue.line.start - 120
            var alreadySorted = true
            var prevStart = -Double.infinity
            for l in lines {
                guard l.start.isFinite && l.end.isFinite && l.start >= 0 &&
                      l.end > l.start && l.end <= time && l.end >= minEnd else { continue }
                if l.start < prevStart { alreadySorted = false }
                prevStart = l.start
                filtered.append(l)
            }
            if !alreadySorted { filtered.sort { $0.start < $1.start } }
            turns = filtered
            var lastEnd = -Double.infinity
            var collisions = Set<Int>()
            for (i, line) in turns.enumerated() {
                if line.start < lastEnd || (i + 1 < turns.count && line.end > turns[i + 1].start)
                    || line.text.utf8.count > 4096 || DialogueCoach.isBlankText(line.text) {
                    collisions.insert(i)
                }
                lastEnd = max(lastEnd, line.end)
            }
            guard let match = turns.lastIndex(of: cue.line), !collisions.contains(match) else { return nil }
            // Keep firstIndex semantics if duplicate identical lines exist (which already collide above).
            let exactMatch = turns.firstIndex(of: cue.line)!
            guard !collisions.contains(exactMatch) else { return nil }
            ambiguous = collisions
            index = exactMatch
            var grouped: [Double: [Cue]] = [:]
            grouped.reserveCapacity(cues.count)
            for c in cues where c.line.end <= time {
                grouped[c.line.start, default: []].append(c)
            }
            ideas = grouped
        }

        init(turns: [TranscriptLine], index: Int, sellerIDs: Set<String>, buyer: String?,
             ideas: [Double: [Cue]], ambiguous: Set<Int>) {
            self.turns = turns
            self.index = index
            self.sellerIDs = sellerIDs
            self.buyer = buyer
            self.ideas = ideas
            self.ambiguous = ambiguous
        }

        func previousCue(at i: Int) -> Cue? {
            let line = turns[i]
            guard let matches = ideas[line.start], matches.count == 1,
                  let match = matches.first, match.line == line else { return nil }
            return match
        }

        func isSeller(_ line: TranscriptLine) -> Bool {
            participant(line.speaker).map { sellerIDs.contains($0) } ?? false
        }

        func validReply(_ reply: TranscriptLine, after i: Int, before stop: Int) -> Bool {
            guard i + 1 < stop else { return false }
            for j in (i + 1)..<stop {
                let turn = turns[j]
                guard !ambiguous.contains(j), turn.start - turns[j - 1].end <= 30,
                      isSeller(turn) || (buyer != nil && participant(turn.speaker) == buyer) else { return false }
                if turn == reply { return isSeller(turn) }
            }
            return false
        }
    }
}

extension DialogueCoach {
    /// Batch helper for `CoachStream`: builds the turn timeline, collision set, and cue index
    /// once across all eligible recent cues rather than rebuilding per open cue.
    static func adviseAll(cues: [SalesIntelligence.Cue], lines: [TranscriptLine],
                          sellers: Set<String>, buyers: Set<String>, goal: String?,
                          preferences: Set<SalesIntelligence.Kind>,
                          through time: Double) -> [String: Advice] {
        guard time.isFinite, !Task.isCancelled else { return [:] }
        var eligible: [SalesIntelligence.Cue] = []
        for cue in cues where time - cue.line.end <= 18 && (cue.status == .open || cue.status == .missed) {
            if (0...18).contains(time - cue.line.end) { eligible.append(cue) }
        }
        guard !eligible.isEmpty else { return [:] }
        if eligible.count == 1 {
            let cue = eligible[0]
            let item = advise(cue: cue, cues: cues, lines: lines, sellers: sellers, buyers: buyers,
                              goal: goal, preferences: preferences, through: time)
            return item.evidence.isEmpty ? [:] : [cue.id: item]
        }

        let team = Set(sellers.compactMap(participant))
        let customers = Set(buyers.compactMap(participant))
        let sellerIDs = team.subtracting(customers)
        let goalFocus = objective(goal)

        var maxCutoff = -Double.infinity
        for cue in eligible { maxCutoff = max(maxCutoff, cue.line.start - 120) }

        var allValid: [TranscriptLine] = []
        allValid.reserveCapacity(lines.count)
        var alreadySorted = true
        var prevStart = -Double.infinity
        var earliestEnd = Double.infinity
        for l in lines {
            guard l.start.isFinite && l.end.isFinite && l.start >= 0 &&
                  l.end > l.start && l.end <= time else { continue }
            if l.start < prevStart { alreadySorted = false }
            prevStart = l.start
            if l.end < earliestEnd { earliestEnd = l.end }
            allValid.append(l)
        }
        if !alreadySorted { allValid.sort { $0.start < $1.start } }

        let canShareAllTurns = earliestEnd >= maxCutoff
        var sharedCollisions = Set<Int>()
        var sharedIdeas: [Double: [SalesIntelligence.Cue]] = [:]
        if canShareAllTurns {
            var lastEnd = -Double.infinity
            for (i, line) in allValid.enumerated() {
                if line.start < lastEnd || (i + 1 < allValid.count && line.end > allValid[i + 1].start)
                    || line.text.utf8.count > 4096 || isBlankText(line.text) {
                    sharedCollisions.insert(i)
                }
                lastEnd = max(lastEnd, line.end)
            }
            sharedIdeas.reserveCapacity(cues.count)
            for c in cues where c.line.end <= time {
                sharedIdeas[c.line.start, default: []].append(c)
            }
        }

        var proposals: [String: Advice] = [:]
        proposals.reserveCapacity(eligible.count)
        for cue in eligible {
            if Task.isCancelled { break }
            let item: Advice
            if canShareAllTurns {
                let name = participant(cue.line.speaker)
                if let name, team.contains(name) { continue }
                let buyer = name.flatMap { customers.contains($0) ? $0 : nil }
                guard let match = allValid.firstIndex(of: cue.line), !sharedCollisions.contains(match) else { continue }
                let exchange = Exchange(turns: allValid, index: match, sellerIDs: sellerIDs,
                                        buyer: buyer, ideas: sharedIdeas, ambiguous: sharedCollisions)
                item = adviseFromExchange(exchange, cue: cue, goalFocus: goalFocus,
                                          preferences: preferences, through: time)
            } else {
                item = advise(cue: cue, cues: cues, lines: lines, sellers: sellers, buyers: buyers,
                              goal: goal, preferences: preferences, through: time)
            }
            if !item.evidence.isEmpty { proposals[cue.id] = item }
        }
        return proposals
    }

    /// The caller can reuse a preference snapshot across all turns. Neither
    /// the overlay nor the replay panel needs to query the saved review store.
    static func advise(cue: SalesIntelligence.Cue, cues: [SalesIntelligence.Cue], lines: [TranscriptLine],
                       sellers: Set<String>, buyers: Set<String>, goal: String?,
                       preferences: Set<SalesIntelligence.Kind>, through time: Double) -> Advice {
        guard !Task.isCancelled, let exchange = Exchange(cue: cue, cues: cues, lines: lines,
                                                        sellers: sellers, buyers: buyers, time: time) else {
            return .unavailable
        }
        return adviseFromExchange(exchange, cue: cue, goalFocus: objective(goal),
                                  preferences: preferences, through: time)
    }

    private static func adviseFromExchange(_ exchange: Exchange, cue: SalesIntelligence.Cue,
                                           goalFocus: GoalRule?,
                                           preferences: Set<SalesIntelligence.Kind>,
                                           through time: Double) -> Advice {
        guard let current = exchange.previousCue(at: exchange.index),
              current.id == cue.id, current.kind == cue.kind else { return .unavailable }
        // Status can derive from a later turn in the full recording.
        let visibleStatus = current.statusAt(time)
        guard visibleStatus == .open || visibleStatus == .missed else { return .unavailable }
        let alt = preferences.contains(cue.kind)
        let context = exchange.context(for: current, goal: goalFocus)
        let (question, usedGoal) = wording(for: current, goal: goalFocus, context: context, alternate: alt)
        var used = [current.line] + context.earlier
        var reasons = [current.reason]
        if !context.earlier.isEmpty {
            let topic = cue.kind == .pricing ? "Pricing" : "The same obstacle"
            reasons = ["\(topic) came up in \(context.earlier.count + 1) turns from the same buyer"]
        }
        if let reply = context.reply {
            used.append(reply)
            reasons.append("The topic returned after a possible seller reply")
        } else if let pivot = context.pivot {
            used.append(pivot)
            reasons.append("The seller may have moved to another topic in between")
        }
        if visibleStatus == .missed, exchange.buyer != nil, let reply = current.reply,
           exchange.validReply(reply, after: exchange.index, before: exchange.turns.endIndex) {
            used.append(reply)
            reasons.append("Check the change of topic after this turn")
        }
        if let value = context.outcome {
            used.append(value)
            reasons.append("The buyer also raised a way to measure results")
        }
        if let goal = usedGoal { reasons.append("Goal · " + goal.rawValue) }
        if alt { reasons.append("Trying different wording based on your ratings across meetings") }
        used.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        var evidence: [TranscriptLine] = []
        for line in used where !evidence.contains(line) { evidence.append(line) }
        return Advice(question: question, reason: reasons.joined(separator: ". "), evidence: evidence)
    }
}

private extension SalesIntelligence.Cue {
    func statusAt(_ time: Double) -> SalesIntelligence.Status {
        if let reply, (!reply.end.isFinite || reply.end > time) { return .open }
        return status
    }
}

private extension DialogueCoach {
    struct Context {
        var earlier: [TranscriptLine] = []
        var reply: TranscriptLine?
        var pivot: TranscriptLine?
        var outcome: TranscriptLine?
    }

    /// A new concern on a different topic must not inherit another obstacle's history.
    static func barrier(_ text: String) -> Set<String> {
        let terms: Set<String> = [
            "security", "privacy", "encryption", "sso", "compliance", "hipaa", "gdpr", "soc",
            "legal", "procurement", "approval", "funding", "integration", "implementation",
            "migration", "rollout", "onboarding", "timing", "support", "training", "staffing"
        ]
        return Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)).intersection(terms)
    }
}

private extension DialogueCoach.Exchange {
    /// Scan back from the selected buyer. A gap, overlapping speech, a
    /// different buyer, or an unknown role severs the context for both the
    /// recurrence chain and the earlier success measure.
    func context(for cue: SalesIntelligence.Cue, goal: GoalRule?) -> DialogueCoach.Context {
        var chain = DialogueCoach.Context()
        guard let buyer, cue.kind == .pricing || cue.kind == .blocker else { return chain }
        let terms = cue.kind == .blocker ? DialogueCoach.barrier(cue.line.text) : []
        var next = index
        for i in turns.indices.prefix(index).reversed() {
            let line = turns[i]
            guard !ambiguous.contains(i), turns[i + 1].start - line.end <= 30,
                  next - i <= 6, !Task.isCancelled else { break }
            if isSeller(line) { continue }
            guard DialogueCoach.participant(line.speaker) == buyer else { break }
            guard let prev = previousCue(at: i) else { continue }
            let status = prev.statusAt(cue.line.end)
            if status == .resolved { break }
            if prev.kind == .value && cue.kind == .pricing && goal == .pilot && chain.outcome == nil {
                chain.outcome = line
            }
            guard prev.kind == cue.kind else { continue }
            if prev.kind == .blocker && (terms.isEmpty || DialogueCoach.barrier(line.text) != terms) { break }
            if chain.earlier.count == 2 { break }
            if let reply = prev.reply, reply.end <= turns[next].start, status == .addressed || status == .missed {
                guard validReply(reply, after: i, before: next) else { break }
                if status == .addressed && chain.reply == nil { chain.reply = reply }
                if status == .missed && chain.pivot == nil { chain.pivot = reply }
            }
            chain.earlier.append(line)
            next = i
        }
        return chain
    }
}
