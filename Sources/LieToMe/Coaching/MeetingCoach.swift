import Foundation

/// English transcript rules. Levels describe the latest explicit evidence,
/// not a probability of closing. No video features enter this calculation.
enum MeetingCoach {
    static let goals = ["Agree a next step", "Qualify budget", "Start a pilot", "Reach a decision"]

    static func snapshot(lines: [TranscriptLine], at time: Double, goal: String,
                         mySpeaker: String?, sellers: Set<String> = []) -> CoachSnapshot {
        let me = mySpeaker.flatMap(speakerID)
        var team = Set(sellers.compactMap(speakerID))
        if let me { team.insert(me) }

        // A subtitle is indivisible. Do not attribute any of its text before its end.
        let confirmed = lines.filter {
            $0.start.isFinite && $0.start >= 0 && $0.end.isFinite && $0.end > $0.start &&
            $0.end <= time && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted { $0.end < $1.end }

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
        for line in confirmed {
            guard let who = speakerID(line.speaker) else {
                skipped = true
                continue
            }
            durations[who, default: 0] += line.end - line.start
            guard !team.contains(who) else { continue }
            let text = normalize(line.text)
            guard let signal = classify(text) else { continue }

            progress.record(signal, text: text)
            result.milestones.append(Milestone(time: line.end, label: signal.rawValue,
                                               evidence: "\(line.speaker): “\(line.text)”", level: signal.level))
        }
        if let me, let own = durations[me] {
            result.talkShare = own / durations.values.reduce(0, +)
        }
        if skipped { result.flags.append("Unlabelled speech excluded.") }
        guard durations.keys.contains(where: { !team.contains($0) }) else {
            result.status = "Awaiting buyer speech"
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
        case budgetBlock = "Budget objection"
        case blocker = "Buyer raised a concern"
        case interest = "Buyer need or interest"
        case pricing = "Pricing question"
        case budget = "Buyer stated a budget"
        case pilot = "Pilot requested"
        case decision = "Buyer decision"
        case proposal = "Next step proposed"
        case action = "Buyer action · date open"
        case dated = "Action with owner and date"

        var level: Int {
            switch self {
            case .withdrawn, .budgetBlock, .blocker: return 0
            case .interest: return 1
            case .pricing, .budget, .pilot, .proposal: return 2
            case .decision, .action: return 3
            case .dated: return 4
            }
        }
    }

    private static func speakerID(_ id: String) -> String? {
        let name = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["", "speaker", "unknown", "unknown speaker", "unidentified"].contains(name) ? nil : name
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func classify(_ text: String) -> Signal? {
        // Conservative precedence for mixed or conditional statements.
        if resolved(text) { return nil }
        if text.contains("?") || questionStart(text) {
            // A question about cancellation, approval or funding is not a decision.
            if uncertain(text) { return nil }
            if pilotRequest(text) { return .pilot }
            return pricingQuestion(text) ? .pricing : nil
        }
        if withdrawn(text) { return .withdrawn }
        if budgetBlock(text) { return .budgetBlock }
        if concern(text) { return .blocker }
        if uncertain(text) { return nil }
        if pilotRequest(text) { return .pilot }
        if pricingQuestion(text) { return .pricing }
        // A date in a different sentence is not a deadline for this action.
        if action(text) {
            let clauses = text.components(separatedBy: CharacterSet(charactersIn: ".!;"))
            return clauses.contains { action($0) && date($0) } ? .dated : .action
        }
        if decision(text) { return .decision }
        if proposal(text) { return .proposal }
        if budget(text) { return .budget }
        if interest(text) { return .interest }
        return nil
    }

    // The latest event drives the graph. Only relevant evidence changes each goal.
    private struct Progress {
        var last: Signal?
        var budgetKnown = false
        var decisionMade = false
        var step: Signal?
        var pilot: Signal?

        mutating func record(_ signal: Signal, text: String) {
            last = signal
            switch signal {
            case .withdrawn, .budgetBlock, .blocker:
                if signal != .blocker { budgetKnown = false }
                step = nil
                pilot = nil
                decisionMade = false
            case .budget: budgetKnown = true
            case .decision: decisionMade = true
            case .pilot:
                pilot = signal
                step = signal
            case .action, .dated:
                step = signal
                // The owner, pilot action and deadline must all belong to this clause.
                let clauses = text.components(separatedBy: CharacterSet(charactersIn: ".!;"))
                if let clause = clauses.last(where: { pilotAction($0) }) {
                    pilot = date(clause) ? .dated : .action
                }
            case .proposal: step = signal
            case .interest, .pricing: break
            }
        }

        func guidance(goal: String) -> (status: String, prompt: String) {
            switch last {
            case .withdrawn: return ("Buyer paused", "Would you prefer to stop here or revisit this later?")
            case .budgetBlock: return ("Budget objection", "What cost or scope would fit your budget?")
            case .blocker: return ("Concern raised", "What would need to change to address that concern?")
            default: break
            }
            let target = normalize(goal)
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
                default: return ("Pilot unconfirmed", "Would a pilot help you evaluate the fit?")
                }
            }
            if decisionGoal(target) {
                return decisionMade
                    ? ("Decision stated", "How should we document that decision?")
                    : ("Decision open", "Who will make the decision, and what evidence do they need?")
            }
            if !target.isEmpty && target != normalize(goals[0]) {
                return ("Goal unconfirmed", "What would be a useful next step toward “\(goal.trimmingCharacters(in: .whitespacesAndNewlines))”?")
            }
            switch step {
            case .action: return ("No date set", "When should we expect that step to be complete?")
            case .dated: return ("Owner and date set", "How should we confirm that step is complete?")
            case .proposal: return ("Next step open", "Who will own that step, and when should we check back?")
            case .pilot: return ("Next step open", "Who will schedule the pilot kickoff, and for what date?")
            default: break
            }
            let question: String
            switch last {
            case .pricing: question = "Which scope should we price, and what range would work?"
            case .decision: question = "Who will act on that decision, and by when?"
            case .budget: question = "What scope would you prioritize within that budget?"
            case .interest: question = "What would a successful outcome look like for your team?"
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
        func callAsFunction(_ input: String) -> Bool {
            expression.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) != nil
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
    private static let pilotAction = Pattern(
        #"(?:i|we)(?:'ll| will| am going to| are going to) (?:start|run|schedule|book|arrange|set up) "# +
        #"(?:a |the |our )?(?:pilot|trial|proof of concept|poc)"#)
    private static let pilotRequest = Pattern(
        #"(?:can we|could we|may we|can you|could you|please|(?:i|we)(?:'d| would) like|(?:i|we) want) (?:to )?"# +
        #"(?:run |start |try |do |set up |schedule |arrange |offer |get |have )?(?:a |an |the )?"# +
        #"(?:free |short |paid )?(?:pilot|trial|proof of concept|poc)"#)
    private static let pricingQuestion = Pattern(
        #"how much (?:is|does|would|will|do|are|for)|(?:what|what's|how|can you|could you|please) .{0,45}\b(?:price|pricing|cost|quote|fees)"#)
    private static let questionStart = Pattern(#"^(?:can|could|should|would|will|did|is|are|do|does|what|why|how|when|where|who)"#)
    private static let action = Pattern(
        #"(?:i|we)(?:'ll| will| am going to| are going to) "# +
        #"(?:send|share|schedule|book|organize|arrange|set up|follow up|review|submit|invite|meet|call|email|sign|start|run|"# +
        #"deliver|confirm|approve|prepare|introduce|connect|present|circulate|provide|forward|check with)"#)
    private static let date = Pattern(
        #"today|tomorrow|mon(?:day)?|tue(?:s|sday)?|wed(?:nesday)?|thu(?:rs|rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?"#,
        #"(?:next|this) week|(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?) \d{1,2}(?:st|nd|rd|th)?"#,
        #"\d{1,2}[/-]\d{1,2}(?:[/-]\d{2,4})?|by the \d{1,2}(?:st|nd|rd|th)"#)
    private static let decision = Pattern(
        #"(?:i|we)(?:'ve| have)? (?:decided to (?:go ahead|proceed|move forward|buy|approve|start|sign)|approve|accept|agree to)"#,
        #"(?:i|we) will (?:buy|proceed|move forward|go ahead)|let's (?:move forward|go ahead|proceed|do it)"#,
        #"(?:deal|purchase|pilot) (?:is |has been )?approved"#)
    private static let proposal = Pattern(#"let's (?:meet|schedule|book|set up|follow up|start|run|talk|reconnect|arrange)"#)
    private static let budget = Pattern(
        #"(?:our|my|the) budget (?:is|of|for this is) (?:around |about |up to )?[$€£]?\d[\d,.]*[km]?"#,
        #"(?:our|my|the) budget (?:is |has been )?(?:approved|available)"#,
        #"(?:we|i) (?:have|allocated|budgeted) (?:a |an |the )?(?:approved )?(?:budget|funding|[$€£]?\d[\d,.]*[km]? (?:budget|available|allocated|to spend))"#)
    private static let interest = Pattern(
        #"(?:i|we) (?:need|want|are looking for|struggle with|have a problem)"#,
        #"(?:we're|i'm|we are|i am) (?:interested|looking for|struggling)|our (?:challenge|problem|priority|goal) is"#)
    private static let budgetGoal = Pattern("budget|pricing|cost|funding")
    private static let pilotGoal = Pattern("pilot|trial|proof of concept|poc")
    private static let decisionGoal = Pattern("decision|decide|approval|close|sign")
}
