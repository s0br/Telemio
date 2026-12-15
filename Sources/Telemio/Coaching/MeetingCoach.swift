import Foundation

/// English transcript rules. Levels describe the latest explicit evidence,
/// not a probability of closing. No video features enter this calculation.
enum MeetingCoach {
    static let goals = GoalRule.allCases.map(\.rawValue)

    static func snapshot(lines: [TranscriptLine], at time: Double, goal: String,
                         mySpeaker: String?, sellers: Set<String> = [], buyers: Set<String>? = nil,
                         criterion: GoalCriterion? = nil) -> CoachSnapshot {
        let me = mySpeaker.flatMap(speakerID)
        var team = Set(sellers.compactMap(speakerID))
        if let me { team.insert(me) }
        let clients = buyers.map { Set($0.compactMap(speakerID)).subtracting(team) }

        // A subtitle is indivisible. Do not attribute any of its text before its end.
        var confirmed: [TranscriptLine] = []
        confirmed.reserveCapacity(lines.count)
        var isSorted = true
        var prevEnd = -Double.infinity
        var prevStart = -Double.infinity
        for l in lines where l.start.isFinite && l.start >= 0 && l.end.isFinite && l.end > l.start &&
            l.end <= time && hasNonWhitespace(l.text) {
            if l.end < prevEnd || (l.end == prevEnd && l.start < prevStart) { isSorted = false }
            prevEnd = l.end; prevStart = l.start
            confirmed.append(l)
        }
        if !isSorted {
            confirmed.sort { $0.end == $1.end ? $0.start < $1.start : $0.end < $1.end }
        }

        var result = CoachSnapshot()
        guard !confirmed.isEmpty else { return result }
        guard !team.isEmpty else {
            result.status = "Choose the seller side"
            result.flags = ["Select sellers before attributing buyer statements."]
            return result
        }

        var durations: [String: Double] = [:]
        var skipped = false
        var progress = Progress()
        var speakerCache: [String: String?] = [:]
        let isStandardGoal = goals.contains(goal)
        for line in confirmed {
            let resolvedWho: String?
            if let cached = speakerCache[line.speaker] {
                resolvedWho = cached
            } else {
                let computed = speakerID(line.speaker)
                speakerCache[line.speaker] = computed
                resolvedWho = computed
            }
            guard let who = resolvedWho, team.contains(who) || clients?.contains(who) != false else {
                skipped = true
                progress.pending = nil
                progress.canAmend = false
                continue
            }
            durations[who, default: 0] += line.end - line.start
            let seller = team.contains(who)
            let clean = SalesAction.cleanWhitespace(line.text)
            let norm = lowercaseClean(clean)
            let normRange = NSRange(location: 0, length: (norm as NSString).length)
            let signal = progress.observe(line, who: who, seller: seller, clean: clean, text: norm, range: normRange)
            if let signal { progress.record(signal) }
            var cachedAnchor: SalesAnchor?
            @inline(__always)
            func anchor() -> SalesAnchor {
                if let a = cachedAnchor { return a }
                let a = SalesAnchor(line)
                cachedAnchor = a
                return a
            }
            if let item = progress.commitment, signal != nil, item.evidence.last == anchor() {
                progress.ledger.record(item, buyer: seller ? progress.responsibleSpeaker : who,
                                       seller: seller ? who : progress.sellerOffer?.speaker)
            } else if case .acceptance(let offer, _) = progress.pending?.reply {
                progress.ledger.record(offer, buyer: nil, seller: who)
            }
            if let criterion, !isStandardGoal, criterion.matches(line, seller: seller, accepted: signal == .action || signal == .dated) {
                result.criterionEvidence.append(anchor())
            }
            guard let signal else { continue }
            let turn = anchor()
            func mark(_ value: Signal) -> Milestone {
                Milestone(time: line.end, label: value.rawValue,
                          evidence: "\(line.speaker): “\(line.text)”", level: value.level, turn: turn)
            }
            result.milestones.append(mark(signal))
            // One turn may state both. A blocker, question or hypothetical
            // takes precedence and cannot be promoted by this secondary rule.
            if signal == .need, matchesInterest(norm, range: normRange) {
                result.milestones.append(mark(.interest))
            }
        }
        if let me, let own = durations[me] {
            result.talkShare = own / durations.values.reduce(0, +)
        }
        if skipped { result.flags.append("Unassigned speech excluded.") }
        result.actions = progress.ledger.actions
        result.commitment = progress.ledger.current(progress.candidate(for: goal))
        if progress.conflict { result.flags.append("Conflicting replies. Review the speakers and action.") }
        if criterion != nil && !MeetingCoach.goals.contains(goal) {
            result.hasCounterparty = durations.keys.contains { !team.contains($0) }
            let matches = Set(result.criterionEvidence)
            result.commitment = result.actions.last { $0.evidence.contains(where: matches.contains) }
            result.status = matches.isEmpty ? "Evidence pending" : "Evidence to review"
            result.prompt = matches.isEmpty ? "Which words would confirm this goal?" : "Check the matched turns before confirming a result."
            return result
        }
        guard durations.keys.contains(where: { !team.contains($0) }) else {
            result.status = clients?.isEmpty == true ? "Choose the buyer side" : "Awaiting buyer speech"
            if progress.commitment?.stage == .proposed {
                result.prompt = "Would that next step work for you?"
            }
            return result
        }
        result.hasCounterparty = true
        (result.status, result.prompt) = progress.guidance(goal: goal)
        if progress.last?.level == 0 {
            result.flags.append("Reconfirm any earlier agreement.")
        }
        return result
    }

    /// One sample per user-labelled meeting. Compare a fixed observation across
    /// both groups, excluding the outcome itself and any later statements.
    static func learning(samples: [(milestones: [Milestone], agreed: Bool)]) -> String {
        let yes = samples.filter(\.agreed)
        let no = samples.filter { !$0.agreed }
        guard yes.count >= 3, no.count >= 3 else {
            return "Mark at least 3 meetings per outcome to compare budget evidence (\(yes.count) agreed, \(no.count) without a next step)."
        }
        func hasBudget(_ milestones: [Milestone]) -> Bool {
            milestones.prefix { $0.level < 3 }.contains { $0.label == Signal.budget.rawValue }
        }
        let withStep = yes.filter { hasBudget($0.milestones) }.count
        let withoutStep = no.filter { hasBudget($0.milestones) }.count
        return "Budget stated before a decision or action in \(withStep)/\(yes.count) meetings with an agreed next step and \(withoutStep)/\(no.count) without one. Descriptive only."
    }

    private enum Signal: String {
        case withdrawn = "Buyer declined or paused"
        case sellerWithdrawal = "Seller withdrew a step"
        case budgetBlock = "Budget objection"
        case blocker = "Buyer raised a concern"
        case need = "Buyer stated a need"
        case interest = "Buyer expressed interest"
        case pricing = "Pricing question"
        case budget = "Buyer stated a budget"
        case pilot = "Pilot requested"
        case decision = "Buyer decision"
        case proposal = "Next step proposed"
        case offer = "Seller proposed a step"
        case conditional = "Agreement qualified"
        case action = "Buyer action · date open"
        case dated = "Action with owner and date"

        var level: Int {
            switch self {
            case .withdrawn, .sellerWithdrawal, .budgetBlock, .blocker, .conditional: return 0
            case .need, .interest: return 1
            case .pricing, .budget, .pilot, .proposal, .offer: return 2
            case .decision, .action: return 3
            case .dated: return 4
            }
        }
    }

    @inline(__always)
    private static func hasNonWhitespace(_ s: String) -> Bool {
        if s.isEmpty { return false }
        if s.utf8.allSatisfy({ $0 < 0x80 }) {
            for b in s.utf8 {
                if !(b == 0x20 || (b >= 0x09 && b <= 0x0D)) { return true }
            }
            return false
        }
        return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @inline(__always)
    private static func lowercaseClean(_ clean: String) -> String {
        if clean.utf8.allSatisfy({ $0 < 0x80 }) {
            var hasUpper = false
            for b in clean.utf8 {
                if b >= 65 && b <= 90 { hasUpper = true; break }
            }
            if !hasUpper { return clean }
            var out = [UInt8]()
            out.reserveCapacity(clean.utf8.count)
            for b in clean.utf8 {
                out.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
            }
            return String(decoding: out, as: UTF8.self)
        }
        return clean.lowercased()
    }

    private static func speakerID(_ id: String) -> String? {
        let name = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch name {
        case "", "speaker", "unknown", "unknown speaker", "unidentified", "observer", "unassigned": return nil
        default: return name
        }
    }

    private static func normalize(_ text: String) -> String {
        lowercaseClean(SalesAction.cleanWhitespace(text))
    }

    @inline(__always)
    private static func hasSubstring(_ s: String, _ needle: StaticString) -> Bool {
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

    private static let questionStartWords: Set<Substring> = [
        "can", "could", "should", "would", "will", "did", "is", "are", "do", "does",
        "what", "why", "how", "when", "where", "who"
    ]

    private static let uncertainSingleWords: Set<Substring> = [
        "no", "not", "never", "nobody", "cannot", "without", "if", "unless",
        "maybe", "perhaps", "might", "possibly", "hypothetically", "assuming",
        "provided", "pending", "uncertain", "doubt", "depends", "probably",
        "tentative", "unsure"
    ]

    /// Pure-Swift exact equivalent of `questionStart` regex `^(?:can|could|...)\b` (avoids ICU regex on every buyer turn).
    @inline(__always)
    private static func matchesQuestionStart(_ t: String) -> Bool {
        if !t.utf8.allSatisfy({ $0 < 0x80 }) { return questionStart(t) }
        var end = t.startIndex
        while end < t.endIndex {
            let u = t.utf8[end]
            let isWord = (u >= 97 && u <= 122) || (u >= 48 && u <= 57) || u == 95
            if !isWord { break }
            end = t.index(after: end)
        }
        guard end > t.startIndex else { return false }
        return questionStartWords.contains(t[t.startIndex..<end])
    }

    /// Pure-Swift exact equivalent of `uncertain` regex (zero ICU backtracking on `\w+n't`).
    @inline(__always)
    private static func matchesUncertain(_ t: String, range: NSRange) -> Bool {
        if !t.utf8.allSatisfy({ $0 < 0x80 }) { return uncertain.matches(t, range: range) }
        // Fast ASCII word tokenizer matching ICU `\b` word boundaries ([a-z0-9_]).
        let utf8 = t.utf8
        var i = utf8.startIndex
        let end = utf8.endIndex
        var prevWord: Substring = ""
        var prevEndedBeforeSpace = false
        while i < end {
            // Skip non-word chars, tracking if gap is a single space (for exact 2-word phrases).
            var gapCount = 0
            var singleSpace = false
            while i < end {
                let u = utf8[i]
                let isWord = (u >= 97 && u <= 122) || (u >= 48 && u <= 57) || u == 95
                if isWord { break }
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
            let word = t[wStart..<i]
            if uncertainSingleWords.contains(word) { return true }
            // Check `\w+n't\b`: word ends with "n", followed immediately by "'t" and non-word/end.
            if word.utf8.count >= 2 && word.utf8.last == 110 /* 'n' */ && i < end && utf8[i] == 39 /* '\'' */ {
                let afterApos = utf8.index(after: i)
                if afterApos < end && utf8[afterApos] == 116 /* 't' */ {
                    let afterT = utf8.index(after: afterApos)
                    if afterT == end {
                        return true
                    }
                    let nextU = utf8[afterT]
                    let nextIsWord = (nextU >= 97 && nextU <= 122) || (nextU >= 48 && nextU <= 57) || nextU == 95
                    if !nextIsWord { return true }
                }
            }
            if prevEndedBeforeSpace && singleSpace {
                if (prevWord == "could" && word == "be") ||
                    (prevWord == "waiting" && word == "on") ||
                    (prevWord == "subject" && word == "to") ||
                    (prevWord == "would" && word == "have") ||
                    (prevWord == "you" && word == "said") ||
                    (prevWord == "they" && word == "said") ||
                    (prevWord == "for" && word == "example") {
                    return true
                }
            }
            prevWord = word
            prevEndedBeforeSpace = true
        }
        return false
    }

    @inline(__always)
    private static func matchesWithdrawn(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "not") || hasSubstring(t, "n't") || hasSubstring(t, "no ") ||
                hasSubstring(t, "cancel") || hasSubstring(t, "pause") || hasSubstring(t, "postpone") ||
                hasSubstring(t, "withdraw") || hasSubstring(t, "hold") || hasSubstring(t, "pass") ||
                hasSubstring(t, "never") || hasSubstring(t, "scratch") || hasSubstring(t, "second") ||
                hasSubstring(t, "back") || hasSubstring(t, "changed") || hasSubstring(t, "unable") else { return false }
        return withdrawn.matches(t, range: range)
    }
    @inline(__always)
    private static func matchesResolved(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "no ") || hasSubstring(t, "not") || hasSubstring(t, "n't") else { return false }
        return resolved.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesBudgetBlock(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "budget") || hasSubstring(t, "funding") || hasSubstring(t, "afford") ||
                hasSubstring(t, "expensive") || hasSubstring(t, "costly") || hasSubstring(t, "pricey") ||
                hasSubstring(t, "too high") else { return false }
        return budgetBlock.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesConcern(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "concern") || hasSubstring(t, "worried") || hasSubstring(t, "blocker") ||
                hasSubstring(t, "dealbreaker") || hasSubstring(t, "approval") || hasSubstring(t, "review") ||
                hasSubstring(t, "sign") || hasSubstring(t, "work for us") || hasSubstring(t, "legal") ||
                hasSubstring(t, "security") || hasSubstring(t, "procurement") || hasSubstring(t, "board") ||
                hasSubstring(t, "finance") || hasSubstring(t, "management") else { return false }
        return concern.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesDependency(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "as long as") || hasSubstring(t, "subject to") ||
                hasSubstring(t, "after") || hasSubstring(t, "once") || hasSubstring(t, "upon") else { return false }
        return dependency.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesPilotRequest(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "pilot") || hasSubstring(t, "trial") ||
                hasSubstring(t, "proof of concept") || hasSubstring(t, "poc") else { return false }
        return pilotRequest.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesPricingQuestion(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "how much") || hasSubstring(t, "price") || hasSubstring(t, "pricing") ||
                hasSubstring(t, "cost") || hasSubstring(t, "quote") || hasSubstring(t, "fees") else { return false }
        return pricingQuestion.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesDecision(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "decided") || hasSubstring(t, "approve") || hasSubstring(t, "accept") ||
                hasSubstring(t, "agree") || hasSubstring(t, "will ") || hasSubstring(t, "let's ") else { return false }
        return decision.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesBudget(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "budget") || hasSubstring(t, "funding") ||
                hasSubstring(t, "available") || hasSubstring(t, "allocated") ||
                hasSubstring(t, "to spend") else { return false }
        return budget.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesNeed(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "need") || hasSubstring(t, "require") || hasSubstring(t, "struggl") ||
                hasSubstring(t, "problem") || hasSubstring(t, "looking for") ||
                hasSubstring(t, "challenge") || hasSubstring(t, "priority") || hasSubstring(t, "goal") else { return false }
        return need.matches(t, range: range)
    }

    @inline(__always)
    private static func matchesInterest(_ t: String, range: NSRange) -> Bool {
        guard hasSubstring(t, "interest") || hasSubstring(t, "curious") ||
                hasSubstring(t, "want ") || hasSubstring(t, "like ") else { return false }
        return interest.matches(t, range: range)
    }

    private static func classify(_ text: String, range: NSRange, hasQuestionMark: Bool, isUncertain: inout Bool?) -> Signal? {
        @inline(__always)
        func checkUncertain() -> Bool {
            if let u = isUncertain { return u }
            let u = matchesUncertain(text, range: range)
            isUncertain = u
            return u
        }
        // Conservative precedence for mixed or conditional statements.
        if matchesResolved(text, range: range) { return nil }
        if hasQuestionMark || matchesQuestionStart(text) {
            // A question about cancellation, approval or funding is not a decision.
            if checkUncertain() { return nil }
            if matchesPilotRequest(text, range: range) { return .pilot }
            return matchesPricingQuestion(text, range: range) ? .pricing : nil
        }
        if matchesWithdrawn(text, range: range) { return .withdrawn }
        if matchesBudgetBlock(text, range: range) { return .budgetBlock }
        if matchesConcern(text, range: range) { return .blocker }
        if checkUncertain() { return nil }
        if matchesPilotRequest(text, range: range) { return .pilot }
        if matchesPricingQuestion(text, range: range) { return .pricing }
        if matchesDecision(text, range: range) { return .decision }
        if matchesBudget(text, range: range) { return .budget }
        if matchesNeed(text, range: range) { return .need }
        if matchesInterest(text, range: range) { return .interest }
        return nil
    }

    // The latest event drives the graph. Only relevant evidence changes each goal.
    private struct Progress {
        enum Reply {
            case acceptance(SalesCommitment, SalesAction)
            case sellerConfirmation(SalesCommitment)
            case deadline(SalesCommitment, String)
        }
        var ledger = ActionLedger()
        var conflict = false
        var simultaneous = false
        var pending: (end: Double, reply: Reply)?
        var canAmend = false
        var commitment: SalesCommitment?
        var pilotCommitment: SalesCommitment?
        var pilotAction = false
        var responsibleSpeaker: String?
        var sellerOffer: (speaker: String, action: SalesAction)?
        var last: Signal?
        var budgetKnown = false
        var decisionMade = false
        var step: Signal?
        var pilot: Signal?

        func candidate(for goal: String) -> SalesCommitment? {
            if pilotGoal(normalize(goal)) { return pilotCommitment }
            return commitment
        }

        /// Restrict a short correction to the owner of the immediately preceding action.
        /// Changing a shared date reopens the proposal until the other side agrees.
        mutating func amend(_ line: TranscriptLine, who: String, seller: Bool) -> Signal? {
            guard var current = commitment, current.stage == .accepted else { return nil }
            let joint = sellerOffer?.action.actor == .joint
            if seller {
                guard let offer = sellerOffer, who == offer.speaker, offer.action.actor != .buyer else { return nil }
            } else {
                guard who == responsibleSpeaker,
                      joint || sellerOffer == nil || sellerOffer?.action.actor == .buyer else { return nil }
            }
            guard !current.deadline.isEmpty, let date = SalesAction.correctedDate(line.text, replacing: current.deadline),
                  normalize(current.deadline) != normalize(date) else { return nil }
            current.deadline = date
            current.evidence.append(SalesAnchor(line))
            if joint, let offer = sellerOffer {
                current.stage = .proposed
                pending = (line.end, seller ? .acceptance(current, offer.action) : .sellerConfirmation(current))
            }
            commitment = current
            return joint ? (seller ? .offer : .proposal) : .dated
        }

        mutating func observe(_ line: TranscriptLine, who: String, seller: Bool,
                              clean: String, text: String, range: NSRange) -> Signal? {
            simultaneous = false
            // A reply must be adjacent and close to its prompt. Overlapping
            // speech cannot prove a listener heard a complete proposal.
            let reply = pending.flatMap { (0...30).contains(line.start - $0.end) ? $0.reply : nil }
            pending = nil
            let adjacent = canAmend && commitment?.evidence.last.map {
                (0...30).contains(line.start - $0.end)
            } == true
            canAmend = false
            if let retraction = SalesAction.retractedActionClean(clean) {
                guard var prior = ledger.withdrawal(retraction, who: who, seller: seller),
                      let last = prior.evidence.last, last.end <= line.start else { return nil }
                prior.stage = .declined
                prior.deadline = ""
                prior.owner = ""
                prior.evidence.append(SalesAnchor(line))
                commitment = prior
                pilotAction = retraction.pilot
                if pilotAction { pilotCommitment = prior }
                responsibleSpeaker = nil
                sellerOffer = nil
                return seller ? .sellerWithdrawal : .withdrawn
            }
            if adjacent, let change = amend(line, who: who, seller: seller) { return change }
            let hasQ = text.contains("?")
            if seller {
                if case .sellerConfirmation(var current) = reply,
                   sellerOffer?.speaker == who, accepts.matches(text, range: range) {
                    current.stage = .accepted
                    current.evidence.append(SalesAnchor(line))
                    commitment = current
                    return .dated
                }
                if adjacent, askDate.matches(text, range: range), var current = commitment, current.deadline.isEmpty,
                   current.stage == .accepted, let responsibleSpeaker,
                   sellerOffer == nil || sellerOffer?.action.actor == .buyer {
                    current.evidence.append(SalesAnchor(line))
                    pending = (line.end, .deadline(current, responsibleSpeaker))
                    return nil
                }
                if hasQ, let question = text.firstIndex(of: "?"), question != text.index(before: text.endIndex) {
                    return nil
                }
                guard !matchesUncertain(text, range: range), !matchesDependency(text, range: range),
                      let offer = SalesAction.parseClean(clean) else { return nil }
                sellerOffer = (who, offer)
                let candidate = offer.candidate(from: line, seller: true)
                pending = (line.end, .acceptance(candidate, offer))
                // A seller promising to do something is not evidence of a buyer decision.
                guard offer.proposal else { return nil }
                commitment = candidate
                pilotAction = offer.pilot
                responsibleSpeaker = nil
                return .offer
            }

            var cachedUncertain: Bool? = nil
            @inline(__always)
            func checkUncertain() -> Bool {
                if let u = cachedUncertain { return u }
                let u = matchesUncertain(text, range: range)
                cachedUncertain = u
                return u
            }

            let signal = classify(text, range: range, hasQuestionMark: hasQ, isUncertain: &cachedUncertain)
            let isDependent = matchesDependency(text, range: range)
            if isDependent, !hasQ, signal != .withdrawn, signal != .budgetBlock,
               let action = SalesAction.parseClean(clean), !action.proposal {
                var candidate = action.candidate(from: line, seller: false)
                candidate.stage = .conditional
                commitment = candidate
                pilotAction = action.pilot
                if pilotAction { pilotCommitment = candidate }
                responsibleSpeaker = nil
                sellerOffer = nil
                return .conditional
            }
            if let responsibleSpeaker, who != responsibleSpeaker,
               reply == nil, (signal == .withdrawn || signal == .blocker || signal == .budgetBlock ||
                              (adjacent && (reject.matches(text, range: range) || qualify.matches(text, range: range)))) {
                conflict = true
                ledger.dispute(commitment, at: SalesAnchor(line))
                commitment = ledger.current(commitment)
                return nil
            }
            if signal == .withdrawn || signal == .blocker || signal == .budgetBlock ||
                (!hasQ && (reply != nil || adjacent) &&
                 (reject.matches(text, range: range) || qualify.matches(text, range: range) || isDependent)) {
                let declined = signal == .withdrawn || reject.matches(text, range: range)
                var current = commitment ?? SalesCommitment()
                if case .acceptance(let candidate, let offer) = reply {
                    current = candidate
                    pilotAction = offer.pilot
                }
                current.stage = declined ? .declined : .conditional
                current.evidence.append(SalesAnchor(line))
                if declined { current.deadline = ""; current.owner = "" }
                commitment = current
                if pilotAction { pilotCommitment = current }
                responsibleSpeaker = nil
                return declined ? .withdrawn : (signal ?? .conditional)
            }
            if isDependent { return nil }
            if signal == .pilot {
                // Requesting a trial doesn't establish a responsible person.
                commitment = SalesCommitment(stage: .proposed, action: "Start pilot",
                                             deadline: SalesAction.parseClean(clean)?.deadline ?? "",
                                             evidence: [SalesAnchor(line)])
                pilotCommitment = commitment
                responsibleSpeaker = nil
                pilotAction = true
                return .pilot
            }
            if case .acceptance(var candidate, let offer) = reply,
               let date = SalesAction.replyDate(clean), !checkUncertain() {
                // A changed date is a counterproposal. It still needs agreement.
                let confirmed = !hasQ && normalize(date) == normalize(candidate.deadline)
                    && (text.hasPrefix("yes") || hasSubstring(text, "works"))
                candidate.stage = confirmed ? .accepted : .proposed
                candidate.deadline = date
                if offer.actor == .buyer, confirmed { candidate.owner = line.speaker }
                candidate.evidence.append(SalesAnchor(line))
                commitment = candidate
                pilotAction = offer.pilot
                responsibleSpeaker = who
                if !confirmed, offer.actor == .joint {
                    pending = (line.end, .sellerConfirmation(candidate))
                }
                return confirmed ? .dated : .proposal
            }
            if hasQ, !checkUncertain(), let proposal = SalesAction.parseClean(clean), proposal.proposal {
                commitment = proposal.candidate(from: line, seller: false)
                pilotAction = proposal.pilot
                responsibleSpeaker = nil
                return .proposal
            }
            guard !checkUncertain(), !hasQ else { return signal }
            if case .deadline(var current, let targetWho) = reply,
               targetWho == who, let date = SalesAction.replyDate(clean) {
                current.deadline = date
                current.evidence.append(SalesAnchor(line))
                commitment = current
                return .dated
            }
            if case .acceptance(var candidate, let offer) = reply, accepts.matches(text, range: range) {
                candidate.stage = .accepted
                if offer.actor == .buyer { candidate.owner = line.speaker }
                candidate.evidence.append(SalesAnchor(line))
                commitment = candidate
                pilotAction = offer.pilot
                responsibleSpeaker = who
                return candidate.deadline.isEmpty ? .action : .dated
            }
            let promises = SalesAction.concurrentPromisesClean(clean)
            if promises.count > 1 {
                simultaneous = true
                sellerOffer = nil
                responsibleSpeaker = who
                for (index, action) in promises.enumerated() {
                    var candidate = action.candidate(from: line, seller: false)
                    candidate.segment = index == 0 ? nil : index
                    ledger.record(candidate, buyer: responsibleSpeaker, seller: nil)
                    commitment = candidate
                    pilotAction = action.pilot
                    if pilotAction {
                        pilotCommitment = candidate
                        pilot = candidate.deadline.isEmpty ? .action : .dated
                    }
                }
                return promises.last?.deadline.isEmpty == true ? .action : .dated
            }
            var parsedAction = SalesAction.parseClean(clean)
            if parsedAction == nil {
                // Only split clauses if the cleaned text actually contains a clause separator.
                var hasSep = false
                for b in clean.utf8 {
                    if b == 0x2E || b == 0x21 || b == 0x3B { hasSep = true; break }
                }
                if hasSep {
                    let parts = clean.split(whereSeparator: { $0 == "." || $0 == "!" || $0 == ";" })
                    if parts.count > 1 {
                        for part in parts.reversed() {
                            if let a = SalesAction.parse(String(part)) {
                                parsedAction = a
                                break
                            }
                        }
                    }
                }
            }
            if let action = parsedAction {
                let candidate = action.candidate(from: line, seller: false)
                sellerOffer = nil
                commitment = candidate
                pilotAction = action.pilot
                responsibleSpeaker = who
                if action.proposal { return .proposal }
                return candidate.deadline.isEmpty ? .action : .dated
            }
            return signal
        }

        mutating func record(_ signal: Signal) {
            last = signal
            canAmend = !simultaneous && (signal == .action || signal == .dated)
            switch signal {
            case .sellerWithdrawal:
                step = nil
                if pilotAction {
                    pilot = nil
                    pilotCommitment = commitment
                }
            case .withdrawn, .budgetBlock, .blocker, .conditional:
                if signal == .withdrawn || signal == .budgetBlock { budgetKnown = false }
                step = nil
                if pilotAction { pilot = nil }
                decisionMade = false
            case .budget: budgetKnown = true
            case .decision: decisionMade = true
            case .pilot:
                pilot = signal
                step = signal
            case .action, .dated:
                step = signal
                if pilotAction {
                    pilot = signal
                    pilotCommitment = commitment
                }
            case .proposal, .offer:
                step = signal
                if pilotAction {
                    pilot = signal
                    pilotCommitment = commitment
                }
            case .need, .interest, .pricing: break
            }
        }

        func guidance(goal: String) -> (status: String, prompt: String) {
            let target = normalize(goal)
            if pilotGoal(target), !pilotAction, let pilotCommitment, pilotCommitment.stage == .accepted {
                return pilotCommitment.deadline.isEmpty
                    ? ("Pilot date open", "When can we schedule the pilot kickoff?")
                    : ("Pilot action dated", "What should the pilot demonstrate, and who will evaluate it?")
            }
            switch last {
            case .withdrawn: return ("Buyer paused", "Would you prefer to stop here or revisit this later?")
            case .sellerWithdrawal: return ("Seller withdrew a step", "What can we commit to instead?")
            case .budgetBlock: return ("Budget objection", "What cost or scope would fit your budget?")
            case .blocker: return ("Concern raised", "What would need to change to address that concern?")
            case .conditional: return ("Conditional", "What needs to happen before we can confirm this step?")
            default: break
            }
            if budgetGoal(target) {
                return budgetKnown
                    ? ("Budget stated", "Who approves spending within that budget?")
                    : ("Budget unknown", "What budget range is available, and who approves it?")
            }
            if pilotGoal(target) {
                switch pilot {
                case .dated: return ("Pilot action dated", "What should the pilot demonstrate, and who will evaluate it?")
                case .action: return ("Pilot date open", "When can we schedule the pilot kickoff?")
                case .pilot: return ("Pilot requested", "Who will run the pilot, and when can it start?")
                case .offer, .proposal: return ("Pilot proposed", "Would that pilot plan work for your team?")
                default: return ("Pilot unconfirmed", "Would a pilot help you evaluate the fit?")
                }
            }
            if decisionGoal(target) {
                return decisionMade
                    ? ("Decision stated", "How should we document that decision?")
                    : ("Decision open", "Who will make the decision, and what evidence do they need?")
            }
            if !target.isEmpty && target != normalize(goals[0]) {
                if let commitment, let topic = ["demo", "proposal", "contract", "quote", "meeting", "review", "follow up"].first(where: {
                    target.contains($0) && commitment.action.lowercased().contains($0)
                }) {
                    if commitment.stage == .accepted {
                        return commitment.deadline.isEmpty
                            ? ("Date open", "When should we plan for the \(topic)?")
                            : ("Action dated", "How will we confirm the \(topic) is complete?")
                    }
                    if commitment.stage == .proposed {
                        return ("Awaiting agreement", "Does that \(topic) work for your team?")
                    }
                }
                return ("Goal unconfirmed", "What would be a useful next step toward “\(goal.trimmingCharacters(in: .whitespacesAndNewlines))”?")
            }
            switch step {
            case .action: return ("No date set", "When should we expect that step to be complete?")
            case .dated: return ("Owner and date set", "How should we confirm that step is complete?")
            case .proposal: return ("Next step open", "Who will own that step, and when should we check back?")
            case .offer: return ("Awaiting agreement", "Would that next step work for you?")
            case .pilot: return ("Next step open", "Who will schedule the pilot kickoff, and for what date?")
            default: break
            }
            let question: String
            switch last {
            case .pricing: question = "Which scope should we price, and what range would work?"
            case .decision: question = "Who will act on that decision, and by when?"
            case .budget: question = "What scope would you prioritize within that budget?"
            case .need: question = "What would a successful outcome look like for your team?"
            case .interest: question = "What problem would you like to solve?"
            default: question = "What would make a next step worthwhile for you?"
            }
            return ("Next step open", question)
        }
    }

    // Compile fixed patterns once. Goal and transcript strings are only ever inputs.
    private struct Pattern {
        let expression: NSRegularExpression
        init(_ alternatives: String...) {
            let body = alternatives.joined(separator: "|")
            expression = try! NSRegularExpression(pattern: #"\b(?:"# + body + #")\b"#)
        }
        @inline(__always)
        func matches(_ input: String, range: NSRange) -> Bool {
            expression.firstMatch(in: input, range: range) != nil
        }
        func callAsFunction(_ input: String) -> Bool {
            expression.firstMatch(in: input, range: NSRange(location: 0, length: (input as NSString).length)) != nil
        }
    }

    private static let resolved = Pattern(
        #"no longer (?:a concern|a blocker|too expensive|an issue|outside|over)"#,
        #"(?:not|isn't|aren't|don't|do not) (?:going to |want to )?(?:cancel|withdraw|concerned|worried)"#,
        #"(?:not|isn't) (?:too |a )?(?:high|expensive|costly|concern|blocker|problem)"#)
    private static let withdrawn = Pattern(
        #"not (?:interested|ready|moving forward|proceeding|going (?:ahead|to)|now|a fit)"#,
        #"(?:actually,? )?(?:we|i) (?:won't|can't|cannot|will not|can no longer) (?:send|share|schedule|meet|run|follow up|make|do|attend|review|call)"#,
        #"no longer|changed (?:my|our) mind|(?:cancel|pause|postpone|withdraw|hold off|put .{1,50} on hold)"#,
        #"let's pass|never mind|scratch that|on second thought|take that back"#,
        #"(?:can't|cannot|won't|don't|will not|do not|unable to) (?:commit|move forward|proceed|sign|buy|approve|go ahead|start|agree|want|make it)"#)
    private static let budgetBlock = Pattern(
        #"too (?:expensive|costly|pricey)|(?:price|cost|quote) is too high|(?:over|outside|beyond) (?:our |the )?budget"#,
        #"(?:can't|cannot|couldn't) afford|no (?:available )?(?:budget|funding)"#,
        #"(?:don't|do not) have (?:the |a |any )?(?:budget|funding)"#,
        #"budget (?:concerns?|constraints?|issues?|problems?)|(?:budget|funding) (?:is |has been )?(?:tight|frozen|blocked|cut|not approved|on hold)|budget isn't approved"#)
    private static let concern = Pattern(
        #"concerned|worried|a (?:blocker|concern|dealbreaker)"#,
        #"(?:need|requires?|waiting for|pending) (?:a |an |our )?(?:legal|security|procurement|board|finance|management|approval|sign.off)"#,
        #"(?:security|legal|procurement) (?:review|approval) (?:first|required|pending)|(?:doesn't|won't) work for us"#)
    private static let uncertain = Pattern(
        #"no|not|never|nobody|\w+n't|cannot|without|if|unless|maybe|perhaps|might|possibly|hypothetically"#,
        #"assuming|provided|could be|pending|waiting on|uncertain|doubt|depends|subject to|would have|you said|they said|for example|probably|tentative|unsure"#)
    private static let askDate = Pattern(
        #"^(?:when|by when|what day|what date|what time|how soon)(?: (?:can you do (?:that|it)|would that be|should we expect (?:that|it)|works for you|can we expect (?:that|it)|do you have in mind))?(?=[.!? ]*$)"#)
    private static let accepts = Pattern(
        #"^(?:(?:yes|yeah|yep|sure|great|perfect|okay|ok|absolutely)[,.!]? )?(?:that works(?: for (?:us|me))?|sounds good(?: to (?:us|me))?|we can do that|i can do that|that would work|let's do (?:it|that)|agreed|confirmed|please do|that sounds good|works for (?:us|me)|go ahead|send (?:it|the invite))(?=[.!, ]*$)"#,
        #"^(?:yes|yeah|yep|sure|absolutely|yes please|yes, please|yes i can|yes, i can|yes, we can)(?=[.!, ]*$)"#)
    private static let reject = Pattern(
        #"^(?:no|nope|no thanks|not now|no thank you)(?=[.!, ]*$)"#,
        #"^(?:no,? )?(?:that|it|this|friday|monday|tuesday|wednesday|thursday|saturday|sunday) (?:won't|will not|doesn't|does not) work"#)
    private static let qualify = Pattern(
        #"^(?:(?:actually|yes|sure|that works)[,.!]? )?(?:only if|provided|unless|if|subject to|maybe|it depends|pending|possibly|tentatively|assuming)"#,
        #"(?:yes|sure|that works|sounds good).{0,40} (?:but|if|unless|after approval|subject to)"#)
    private static let dependency = Pattern(
        #"as long as|subject to"#,
        #"(?:after|once|upon) (?:we (?:get|have) |our )?(?:legal|security|procurement|finance|board|management|approval|sign.off)"#)
    private static let pilotRequest = Pattern(
        #"(?:can we|could we|may we|can you|could you|please|(?:i|we)(?:'d| would) like|(?:i|we) want) (?:to )?"# +
        #"(?:run |start |try |do |set up |schedule |arrange |offer |get |have )?(?:a |an |the )?"# +
        #"(?:free |short |paid )?(?:pilot|trial|proof of concept|poc)"#)
    private static let pricingQuestion = Pattern(
        #"how much (?:is|does|would|will|do|are|for)|(?:what|what's|how|can you|could you|please) .{0,45}\b(?:price|pricing|cost|quote|fees)"#)
    private static let questionStart = Pattern(#"^(?:can|could|should|would|will|did|is|are|do|does|what|why|how|when|where|who)"#)
    private static let decision = Pattern(
        #"(?:i|we)(?:'ve| have)? (?:decided to (?:go ahead|proceed|move forward|buy|approve|start|sign)|approve|accept|agree to)"#,
        #"(?:i|we) will (?:buy|proceed|move forward|go ahead)|let's (?:move forward|go ahead|proceed|do it)"#,
        #"(?:deal|purchase|pilot) (?:is |has been )?approved"#)
    private static let budget = Pattern(
        #"(?:our|my|the) budget (?:is|of|for this is) (?:around |about |up to )?[$€£]?\d[\d,.]*[km]?"#,
        #"(?:our|my|the) budget (?:is |has been )?(?:approved|available)"#,
        #"(?:we|i) (?:have|allocated|budgeted) (?:a |an |the )?(?:approved )?(?:budget|funding|[$€£]?\d[\d,.]*[km]? (?:budget|available|allocated|to spend))"#)
    private static let need = Pattern(
        #"(?:i|we) (?:need|require|struggle with|have a problem)"#,
        #"(?:we're|i'm|we are|i am) (?:looking for|struggling with)"#,
        #"(?:our|my) (?:challenge|problem|priority|goal|requirement) is"#)
    private static let interest = Pattern(
        #"(?:we're|i'm|we are|i am) (?:very |really |quite )?(?:interested|curious)"#,
        #"(?:i|we)(?: want|'d like| would like) (?:to |a |an |the |more )"#,
        #"(?:this|that|it) (?:interests (?:us|me)|sounds interesting)"#)
    private static let budgetGoal = Pattern("budget|pricing|cost|funding")
    private static let pilotGoal = Pattern("pilot|trial|proof of concept|poc")
    private static let decisionGoal = Pattern("decision|decide|approval|close|sign")
}
