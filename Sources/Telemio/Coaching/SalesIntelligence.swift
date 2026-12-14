import CryptoKit
import Foundation

/// Local English wording cues. A topic match links a possible reply, never an outcome.
enum SalesIntelligence {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case pricing, blocker, evaluation, comparison, authority, implementation, clarification, deferral, nextStep, discovery, value, timing

        var title: String {
            switch self {
            case .pricing: return "Pricing Objection"
            case .blocker: return "Blocker"
            case .evaluation: return "Evaluation Request"
            case .comparison: return "Competitor Comparison"
            case .authority: return "Decision Authority"
            case .implementation: return "Implementation"
            case .clarification: return "Clarification"
            case .deferral: return "Deferral"
            case .nextStep: return "Next Step"
            case .discovery: return "Discovery"
            case .value: return "Value & Metrics"
            case .timing: return "Timing"
            }
        }

        var question: String {
            switch self {
            case .pricing:
                return "What range would work, and what needs to stay in scope?"
            case .blocker:
                return "What requirement would we need to meet to move forward?"
            case .evaluation:
                return "What success criteria and end date would make this evaluation decisive?"
            case .comparison:
                return "Which difference matters most in that comparison?"
            case .authority:
                return "Who else must sign off, and what criteria will they check?"
            case .implementation:
                return "What needs to work on day one, and who will set it up?"
            case .clarification:
                return "Which part should I walk through in more detail?"
            case .deferral:
                return "Would you prefer to pause here or set a time to revisit this?"
            case .nextStep:
                return "Who should own that next step, and when should we check in?"
            case .discovery:
                return "Where does this slow your team down most?"
            case .value:
                return "What outcome would make the change worthwhile, and how would you measure it?"
            case .timing:
                return "What is driving that date, and what needs to be ready by then?"
            }
        }
    }

    enum Status: String, Sendable { case open, addressed, resolved, missed }

    struct Cue: Equatable, Sendable, Identifiable {
        let id: String
        let line: TranscriptLine
        let kind: Kind
        let question: String
        let reason: String
        let status: Status
        let reply: TranscriptLine?

        fileprivate func updating(_ status: Status, reply: TranscriptLine) -> Self {
            Self(id: id, line: line, kind: kind, question: question, reason: reason, status: status, reply: reply)
        }
    }

    private static func speakerID(_ speaker: String) -> String? {
        let key = speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "", "speaker", "unknown", "unknown speaker", "unidentified", "observer", "unassigned": return nil
        default: return key
        }
    }

    private static func key(_ line: TranscriptLine) -> String {
        let payload = "\(line.start.bitPattern)|\(line.end.bitPattern)|\(line.speaker.utf8.count)|\(line.speaker)\(line.text)"
        return Data(SHA256.hash(data: Data(payload.utf8))).base64EncodedString()
    }

    /// A completed turn can suggest a question without identifying a buyer.
    /// Only assigned roles in one unambiguous exchange can change follow-up state.
    static func analyze(_ lines: [TranscriptLine], sellers: Set<String>, buyers: Set<String>,
                        through time: Double) -> [Cue] {
        let team = Set(sellers.compactMap(speakerID)), clients = Set(buyers.compactMap(speakerID))
        let turns = lines.filter {
            $0.start.isFinite && $0.start >= 0 && $0.end.isFinite && $0.end > $0.start &&
            $0.end <= time && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }

        var result = [Cue]()
        var previousEnd = -Double.infinity
        var exchange = Exchange()
        for (i, line) in turns.enumerated() {
            if Task.isCancelled { return [] }
            let overlap = previousEnd > line.start || (i + 1 < turns.count && turns[i + 1].start < line.end)
            previousEnd = max(previousEnd, line.end)
            let who = speakerID(line.speaker)
            let seller = who.map { team.contains($0) && !clients.contains($0) } ?? false
            let buyer = who.map { clients.contains($0) && !team.contains($0) } ?? false
            guard !overlap, line.text.utf8.count <= 4096 else {
                exchange = Exchange()
                continue
            }
            let s = line.text.lowercased().replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !reported(s) else {
                exchange = Exchange()
                continue
            }
            exchange.expire(at: line.end)
            if seller {
                exchange.answer(s, line: line, cues: &result)
                continue
            }
            if !buyer || who != exchange.buyer { exchange = Exchange() }
            if buyer { exchange.buyer = who }
            if closure(s) && !s.contains("?") && !qualified(s) {
                exchange.resolve(s, line: line, cues: &result)
            }
            guard let (kind, reason) = classify(s) else { continue }
            let cue = Cue(id: key(line), line: line, kind: kind, question: followUp(kind, s),
                          reason: reason, status: .open, reply: nil)
            if buyer { exchange.add(cue, text: s, index: result.count) }
            result.append(cue)
        }
        return result
    }

    /// Keep a short list of unresolved topics. A seller pivot is evidence of
    /// a missed opportunity only while a specific assigned question is open.
    private struct Exchange {
        struct Pending {
            let index: Int
            let end: Double
            let topics: Set<Subject>
        }
        var buyer: String?
        var pending: [Pending] = []

        mutating func expire(at time: Double) {
            pending.removeAll { time - $0.end > 60 }
        }

        mutating func add(_ cue: Cue, text: String, index: Int) {
            if pending.count == 8 { pending.removeFirst() }
            // "How much does a trial cost?" still needs a price response.
            var topics = Subject.match(text)
            if cue.kind == .pricing || (cue.kind == .clarification && money(text)) {
                topics = [.price]
            }
            pending.append(Pending(index: index, end: cue.line.end, topics: topics))
        }

        mutating func answer(_ s: String, line: TranscriptLine, cues: inout [Cue]) {
            guard !pending.isEmpty else { return }
            let topics = Subject.match(s)
            let pivoted = pivot(s)
            let relevant = pending.last { !$0.topics.isDisjoint(with: topics) }
            let amount = topics.contains(.price) && s.contains(where: \.isNumber)
            if let item = relevant, !pivoted, !deferReply(s), amount || s.split(separator: " ").count >= 3 {
                cues[item.index] = cues[item.index].updating(.addressed, reply: line)
            } else if let item = pending.last, pivoted, relevant == nil,
                      cues[item.index].status == .open, line.start - item.end <= 25 {
                cues[item.index] = cues[item.index].updating(.missed, reply: line)
            }
        }

        mutating func resolve(_ s: String, line: TranscriptLine, cues: inout [Cue]) {
            let topics = Subject.match(s)
            let candidates = pending.filter { topics.isEmpty || !$0.topics.isDisjoint(with: topics) }
            guard let item = candidates.last, candidates.count == 1 else { return }
            if topics.isEmpty {
                guard line.start - item.end <= 20, directReference(s) else { return }
            }
            cues[item.index] = cues[item.index].updating(.resolved, reply: line)
            pending.removeAll { $0.index == item.index }
        }
    }

    private enum Subject: Hashable {
        case price, security, approval, rollout, evaluation, timing, comparison, value, need, next

        static func match(_ text: String) -> Set<Self> {
            var result = Set<Self>()
            for token in text.split(whereSeparator: { !$0.isLetter }) {
                switch token {
                case "price", "pricing", "cost", "costs", "afford", "fee", "fees", "quote", "budget",
                     "expensive", "discount", "cheaper", "costly", "funding", "dollars", "affordable":
                    result.insert(.price)
                case "security", "privacy", "compliance", "encryption", "sso", "audit", "hipaa", "soc":
                    result.insert(.security)
                case "approve", "approves", "approval", "approver", "signoff", "decide", "decides", "procurement",
                     "decision", "cfo", "board", "legal", "finance", "stakeholders":
                    result.insert(.approval)
                case "implement", "implementation", "rollout", "launch", "migrate", "migration", "integrate",
                     "integrations", "integration", "setup", "onboarding", "deploy", "deployment":
                    result.insert(.rollout)
                case "pilot", "trial", "evaluation", "demo", "proof", "poc": result.insert(.evaluation)
                case "deadline", "date", "timeline", "timing", "quarter", "weeks", "months": result.insert(.timing)
                case "comparison", "compare", "vendor", "competitor", "switching", "alternative": result.insert(.comparison)
                case "roi", "mau", "dau", "adoption", "savings", "metric", "metrics", "payback", "measure", "success":
                    result.insert(.value)
                case "problem", "challenge", "priority", "goal", "workflow": result.insert(.need)
                case "proposal", "invite", "meeting", "call", "schedule": result.insert(.next)
                default: break
                }
            }
            if text.contains(where: { "$€£".contains($0) }) || text.contains("per seat") ||
                text.contains("what range") || text.contains("how much does") {
                result.insert(.price)
            }
            if text.contains("sign off") || text.contains("signs off") || text.contains("sign-off") {
                result.insert(.approval)
            }
            if text.contains("next step") || text.contains("follow up") { result.insert(.next) }
            return result
        }
    }

    // Every pattern is fixed at compile time. Transcript strings are never
    // regex patterns or part of an identifier displayed outside this engine.
    private struct Pattern {
        let regex: NSRegularExpression
        init(_ alternatives: String...) {
            regex = try! NSRegularExpression(pattern: #"\b(?:"# + alternatives.joined(separator: "|") + #")\b"#)
        }
        func callAsFunction(_ s: String) -> Bool {
            regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
    }

    private static let reportedWords = Pattern(
        #"hypothetical(?:ly)?|suppose|assuming|pretend|imagine|for example|what if|let's say|in theory"#,
        #"said|says|saying|told|reported|claimed|mentioned|joking|kidding|sarcasm|the example|they think"#,
        #"^(?:if|unless|whenever|would it be|would that be) (?:it|this|that|the|we|i|too)"#)
    private static func reported(_ text: String) -> Bool {
        text.contains(where: { "\"“”«»".contains($0) }) || reportedWords(text)
    }
    private static let directReference = Pattern(#"^(?:that|it|this) (?:answers?|resolves?|addresses?|clears? up|settles?|is)"#)
    private static let closure = Pattern(
        #"(?:that|this|it) (?:answers?|resolves?|addresses?|clears? up|settles?) (?:it|that|(?:the|our|my) (?:\w+ )?(?:question|concern|issue|objection|problem|blocker))"#,
        #"(?:no longer|isn't|is not|not) (?:a |an )?(?:issue|concern|problem|blocker|too expensive|too high)"#,
        #"(?:concern|issue|problem|blocker|question) (?:is |has been )(?:now )?(?:resolved|addressed|answered|cleared)"#,
        #"(?:within|fits) (?:the|our|my) budget|(?:we|i) can afford (?:that|it|this) now"#)
    private static let qualified = Pattern(
        #"unless|if|but|however|maybe|might|pending|subject to|still|not (?:yet|sure|resolved|answered|within)|isn't within|never"#)
    private static let deferReply = Pattern(
        #"haven't (?:covered|discussed)|(?:not|won't|can't|cannot) (?:discuss|cover|answer|talk about)"#,
        #"(?:discuss|cover|answer|talk about) .{1,36} (?:later|another time)"#)
    private static let pivot = Pattern(
        #"let's (?:move (?:on|to)|switch (?:gears|topics)|skip|leave that|change the subject)"#,
        #"moving on|next (?:slide|topic|item)|back to (?:the|our) demo|on another note|in other news"#)

    private static func followUp(_ kind: Kind, _ s: String) -> String {
        switch kind {
        case .pricing where s.contains("budget") || s.contains("funding"):
            return "What range has been approved, and what should we include first?"
        case .clarification where Subject.match(s).contains(.price):
            return "Which quantities and fees should I break out in the quote?"
        case .blocker where Subject.match(s).contains(.security):
            return "What evidence would your security team need from us?"
        case .authority where s.contains("cfo") || s.contains("finance"):
            return "Which numbers will finance want to see before signing off?"
        case .evaluation where s.contains("demo"):
            return "What should we demonstrate using an example from your team?"
        case .value where s.contains("measuring") || s.contains("success criteria"):
            return "Which result would count as success, and how would you check it?"
        case .value where s.contains("adoption") || s.contains("mau") || s.contains("active users"):
            return "What would count as regular use for your team?"
        case .implementation where s.contains("integrat"):
            return "Which system should the integration connect to first?"
        default: return kind.question
        }
    }

    private static let query = Pattern(#"^(?:how|what|what's|which|who|where|when|why|does|do|is|are|could|can|will|would|may|please)"#)
    private static let negated = Pattern(
        #"no longer|not (?:too|an? (?:problem|concern|issue|blocker)|concerned|worried|interested|looking|asking|requesting|considering|planning|evaluating|comparing|going to)"#,
        #"(?:isn't|aren't|wasn't|weren't|don't|do not|didn't|doesn't|never|won't) (?:really )?(?:an?|too|want|need|require|plan|have (?:an? )?(?:problem|concern))"#,
        #"no (?:issues?|problems?|concerns?|blockers?|budget constraints?|need for)|would be too expensive"#,
        #"don't have blockers|don't have any blockers|no budget issues|don't worry about"#,
        #"won't be an issue|won't be a problem|not expensive"#,
        #"within budget|budget is approved|already approved"#,
        #"already signed off|no approval needed|no sign off needed|easy to implement"#,
        #"no migration needed"#)
    private static let priceIssue = Pattern(
        #"too (?:pricey|costly)|(?:couldn't|can not) afford|(?:over|outside|beyond|above|exceeds?) (?:our |my |the )?budget"#,
        #"(?:price|pricing|cost|quote|fee|fees) (?:is|are|seems?|looks?) (?:a (?:problem|concern|blocker)|(?:too |really |very )?high)"#,
        #"(?:budget|funding) (?:is |was |has been )?(?:tight|frozen|cut|limited|blocked)|(?:we|i) (?:have no|don't have|do not have) (?:any |a |the )?(?:budget|funding)"#,
        #"too expensive|can't afford|cannot afford|pricing is too high|costs too much|more than we can afford"#,
        #"(?:doesn't|does not|won't) fit (?:in )?(?:our|my|the) budget|(?:isn't|is not) affordable"#,
        #"(?:concerned|worried) about (?:the |your )?(?:price|pricing|costs?|fees?)"#,
        #"hard to justify the cost|need a discount|sticker shock|more than we budgeted|out of budget"#)
    private static let obstacle = Pattern(
        #"(?:i'm|we're|i am|we are) (?:really |very |still )?(?:worried|concerned|skeptical|unsure) (?:about|of|that)"#,
        #"(?:our|my) (?:main |biggest )?concern is|is (?:a |an )?(?:concern|problem|issue|risk) for (?:us|me)"#,
        #"(?:i|we) have (?:a |some )?(?:concerns?|reservations?) about"#,
        #"(?:can't|cannot|unable to|won't) (?:move forward|proceed|sign|buy|switch)(?: unless| until| without| because)"#,
        #"dealbreaker|deal breaker|showstopper|non starter|hard blocker|blocked by|blocking us"#,
        #"(?:can't|cannot|unable to) get approval|(?:security|legal|procurement) (?:is )?(?:blocking|holding up)"#,
        #"is a blocker|won't pass security|won't pass infosec|won't pass legal|legal won't allow"#,
        #"legal won't approve|security won't allow|compliance requires|require soc 2|requires soc 2"#,
        #"need soc 2|require soc2|need soc2|require hipaa|need hipaa|require gdpr|require fedramp"#,
        #"require sso|need sso"#)
    private static let decision = Pattern(
        #"(?:need|needs|require|requires|must|have to|has to|waiting for) (?:our |the |a |an )?(?:\w+ )?(?:approval|approve|sign[- ]off|decision)"#,
        #"(?:who|cfo|procurement|finance|legal|board) (?:else )?(?:has to |must |needs to |can |will )?(?:decides?|approves?|signs? off|makes? the decision)"#,
        #"decision.maker|(?:i|we)(?:'m| am| are|'re) not (?:authorized|able) to (?:sign|approve)"#,
        #"loop in .{1,28}sign[- ]off|(?:need|needs) to sign[- ]off|get buy.in|need approval|needs approval|not my call|board approval"#,
        #"(?:need|require|waiting for) (?:our |the |my )?\w+ to (?:approve|sign[- ]off|decide)"#,
        #"(?:get|secure|require) (?:a |the )?sign[- ]off|(?:check|speak) with (?:my|our) (?:manager|boss|cfo|director)"#,
        #"involve procurement|through procurement|owns the budget|controls the budget"#,
        #"makes the call|talk to my boss|ask my boss"#)
    private static let comparison = Pattern(
        #"compared to|compare to|compare with|compare against|stack up against|versus|vs|moving off"#,
        #"competing with"#,
        #"better than|different from|differ from"#)
    private static let nonCompetitor = Pattern(
        #"than before|than yesterday|than last|than nothing|than spreadsheets|than manual|than expected|than average"#,
        #"from before|from yesterday|from last|replacing manual|replacing spreadsheets"#,
        #"(?:to|with|against|versus|vs) (?:before|last|yesterday|today|our target|the previous)"#)
    private static let alternatives = Pattern(
        #"(?:switch(?:ing)? from|replacing|also (?:looking at|considering|evaluating)) (?:our|another|the (?:other|current)|\w+ and) (?:\w+ )?(?:vendor|supplier|alternative|competitor|platform)"#,
        #"(?:our|the) (?:other|current|existing) (?:provider|vendor|solution) (?:is|costs?|offers?|includes?)"#)
    private static let competitors = Pattern(
        #"salesforce|hubspot|gong|chorus|clari|outreach|salesloft|apollo|zoominfo|pipedrive|zendesk"#,
        #"intercom|jira|asana|datadog|snowflake|tableau|looker|okta"#)
    private static let comparisonContext = Pattern(#"also (?:looking at|considering|evaluating)|cheaper|faster|costs less|switch(?:ing)? from|instead of|replacing"#)
    private static let requested = Pattern(#"need|want|require|request|interested in|looking for|ready to|would like|like to|let's|we'll|i'll|send|please"#)
    private static let trial = Pattern(#"pilot|trial|demo|poc|proof.of.concept|test drive|sandbox access|test environment|evaluation period"#)
    private static let money = Pattern(#"pricing|priced|prices?|costs?|quotes?|fees?|budget|discount|per seat|per user|how much (?:does|is|do|are|would|for) (?:it|this|that|you|your|a|the)"#)
    private static let setup = Pattern(#"implement|implementation|deployment|onboarding|setup|migration|migrate|integrat(?:e|ion|ions)|rollout|roll out|deploy|training our team"#)
    private static let nextAction = Pattern(
        #"next steps?|send (?:us |me )?(?:a |the )?(?:proposal|agreement|invite|contract)"#,
        #"(?:schedule|book|set up) (?:a |another |our |the )?(?:meeting|call|follow.up)|can we meet|let's meet"#,
        #"send a proposal|send the proposal|send an order form|on the calendar|share the deck"#,
        #"let's schedule|let's reconnect|review redlines"#)
    private static let delay = Pattern(
        #"(?:let's|we should|can we|we need to|we have to) (?:hold off|wait|postpone|pause|revisit|defer|push (?:this|it) back)"#,
        #"not right now|not a priority|pause on this|revisit this later|revisit in|revisit next"#,
        #"circle back next|reach back out in|touch base next|follow up next quarter"#,
        #"follow up next year|follow up in a few|wait until|push this to|push it to"#,
        #"too busy right now|no bandwidth right now|maybe later|not ready yet|table this"#,
        #"not until next"#)
    private static let valueDirect = Pattern(
        #"return on investment|measure roi|prove roi|show roi|payback period|cost savings"#,
        #"save us time|saves us time|save hours|justify the spend|impact on revenue"#,
        #"increase revenue|reduce churn|cut costs|measurable impact|quantify the value"#,
        #"costing us|hours (?:per|a) (?:day|week|month)|how much time (?:would|could|can|will|do) we save"#)
    private static let measures = Pattern(
        #"mau|dau|wau|nps|csat|arr|nrr|kpi|kpis|active users|retention rate|conversion rate"#,
        #"activation rate|win rate|ramp time"#,
        #"adoption|metrics?|success|results?|benefits?|impact|excitement|roi|payback"#)
    private static let metricContext = Pattern(
        #"measure|track|improve|increase|reduce|boost|target|drive|goal|benchmark"#,
        #"measuring|as a metric|define|success criteria|what counts as"#)
    private static let pain = Pattern(
        #"current workflow|our workflow is|biggest challenge|biggest pain|struggling with"#,
        #"hard time with|trying to solve|looking to improve|our goal is|doing it manually"#,
        #"track it manually|track everything manually|takes us hours|takes too long"#,
        #"major bottleneck|falling through the cracks|no visibility into"#,
        #"slowing us down|(?:our|my) (?:problem|challenge|priority|pain point) is|struggle with"#)
    private static let when = Pattern(
        #"up for renewal|renewal is|contract renews|contract expires|contract is up|go live by"#,
        #"go live in|go live before|live before|launch by|target date|hard deadline|our deadline"#,
        #"deadline is|need this by|need it by|need it live|time sensitive|in place by"#,
        #"when can we start|timeline is"#)
    private static let explanation = Pattern(
        #"can you clarify|could you clarify|what do you mean by|can you explain|could you explain"#,
        #"does that include|is that included|walk me through|how does that work"#,
        #"what(?: is|'s) included"#)

    private static func isComparison(_ c: String) -> Bool {
        if nonCompetitor(c) { return false }
        return comparison(c) || alternatives(c) || (competitors(c) && comparisonContext(c))
    }

    private static func isValue(_ c: String) -> Bool {
        valueDirect(c) || (measures(c) && metricContext(c))
    }

    private static func classify(_ s: String) -> (Kind, String)? {
        let clauses = s.components(separatedBy: CharacterSet(charactersIn: ".!;,"))
            .flatMap { $0.components(separatedBy: " but ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !negated($0) && !closure($0) }
        var fallback: (Kind, String)?
        for c in clauses {
            let question = c.contains("?") || query(c)
            let ask = question || requested(c)
            if !question && priceIssue(c) { return (.pricing, "Price or budget barrier expressed") }
            if !question && obstacle(c) { return (.blocker, "A specific obstacle or concern was raised") }
            if delay(c) { return (.deferral, "Timeline deferred or deprioritized") }
            guard fallback == nil else { continue }
            if isComparison(c) { fallback = (.comparison, "Competitor or alternative comparison raised") }
            else if decision(c) { fallback = (.authority, "Stakeholder or approval authority referenced") }
            else if isValue(c) { fallback = (.value, "An outcome or a way to measure it came up") }
            else if ask && money(c) && !c.contains("how much time") { fallback = (.clarification, "Pricing or commercial clarification requested") }
            else if ask && trial(c) { fallback = (.evaluation, "Trial, demo or evaluation requested") }
            else if ask && nextAction(c) { fallback = (.nextStep, "Concrete next step or follow-up proposed") }
            else if ask && setup(c) { fallback = (.implementation, "Setup, integration or rollout discussed") }
            else if when(c) { fallback = (.timing, "Timeline or renewal date mentioned") }
            else if explanation(c) { fallback = (.clarification, "Product or scope clarification requested") }
            else if pain(c) { fallback = (.discovery, "Current workflow, pain point or goal shared") }
        }
        return fallback
    }
}
