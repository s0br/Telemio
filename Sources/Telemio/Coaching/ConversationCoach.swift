import Foundation

/// Local, English-language replay prompts. A topic or reaction must have
/// textual evidence. A gesture cannot assign a role, intent or decision.
enum ConversationCoach {
    enum Topic: String, Sendable {
        case budget, price, decision, evaluation, adoption, rollout, next, discovery, risk, alternative, trial, returnValue

        var coaching: (String,String) {
            switch self {
            case .budget: ("Explore the budget constraint","What range would make this workable?")
            case .price: ("Clarify the price comparison","What are you comparing that price with?")
            case .decision: ("Find out who signs off","Who else needs to weigh in, and what will they need to see?")
            case .evaluation: ("Define what success looks like","Which result would tell you this was worth doing?")
            case .adoption: ("Check how adoption will be measured","What would count as regular use for your team?")
            case .rollout: ("Check the rollout plan","What needs to happen before your team can go live?")
            case .next: ("Confirm the next step","Who will take this forward, and by when?")
            case .discovery: ("Go deeper on the problem","What happens if that stays the same for another quarter?")
            case .risk: ("Clarify the requirement","What would your team need to see to clear that hurdle?")
            case .alternative: ("Understand the alternative","What would make switching worthwhile?")
            case .trial: ("Set a goal for the pilot","What should the pilot prove before you decide?")
            case .returnValue: ("Quantify the impact","What does that cost your team in a typical month?")
            }
        }
    }

    struct Turn: Sendable {
        let line: TranscriptLine
        let topic: Topic
        let question: Bool
        let ordinal: Int
        let continuation: TranscriptLine?
    }

    private static func topic(_ text: String) -> (Topic,Bool)? {
        let s = text.lowercased().replacingOccurrences(of:"’",with:"'")
        let tokens = s.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        let words = Set(tokens)
        func has(_ keys: String...) -> Bool { keys.contains(where:words.contains) }
        func mentions(_ phrases: String...) -> Bool { phrases.contains(where:s.contains) }
        let question = s.contains("?") || ["what","where","when","why","how","who","which","could","would","can","does","do","is","are"].contains(tokens.first ?? "")
        guard tokens.count >= 2, !mentions("for example, if","hypothetically","pretend that","imagine if","let's say","they said","he said","she said","you said","someone said","“","”","\"") else { return nil }
        let action = has("need","needs","must","require","requires","want","ready","looking","schedule","send","book","let's","we'll","i'll")
        if mentions("not a problem","not an issue","no concerns","not too expensive","isn't too expensive","no longer a concern","isn't a concern","no budget constraints","not a concern","not worried","no issues with","no problem with") { return nil }
        if !question && mentions("too expensive","can't afford","cannot afford","over budget","out of budget","outside our budget","beyond our budget","no budget","don't have the budget","too costly","too high for us") { return (.budget,question) }
        if !mentions("how much time","how much longer") && (has("budget","price","prices","pricing","cost","costs","quote","fees","fee","discount","expensive","cheaper","afford") || mentions("how much","per seat")) {
            if question || action || has("concern","problem","high","higher","limited","tight") || s.contains("$") { return (.price,question) }
        }
        if has("procurement","approval","approver","approve","approves","signoff","stakeholders") || mentions("sign off","sign-off","signs off","decision maker","who decides","decision process","our cfo","our board") { return (.decision,question) }
        if mentions("next steps","next step","follow up","follow-up","send the invite","send a proposal","send the proposal","schedule a call","book a call","meet next","set up a meeting","schedule a meeting","meet on","can we meet") { return (.next,question) }
        if has("pilot","trial","demo","poc") && (question || action || has("evaluate","test")) { return (.trial,question) }
        if has("security","compliance","integration","integrations","policy","privacy","legal","integrate") && (question || action || has("concern","blocker","issue","worried","risk")) { return (.risk,question) }
        if has("timeline","launch","rollout","migration","onboarding","implementation","deploy","deadline") && (question || action || has("late","delay","delayed","soon","time","tight")) { return (.rollout,question) }
        if has("competitor","competitors","alternative","alternatives","vendor","switching") && (question || action || has("already","currently","existing","use")) { return (.alternative,question) }
        if mentions("return on investment","hours a week","hours per week","hours a day","costing us","saving us","how much time") || has("roi","payback") { return (.returnValue,question) }
        if has("adoption","mau","dau","retention","activation") || mentions("active users","started using","customer usage") { return (.adoption,question) }
        if has("measuring","measure","metric","metrics","success","kpi","kpis") && (question || action || has("using","evaluate")) { return (.evaluation,question) }
        if mentions("struggling with","struggle with","our biggest","challenge is","problem is","having trouble","pain point","what's stopping","hardest part","what would change","slowing us down","holding us back","takes too long") { return (.discovery,question) }
        return nil
    }

    static func turns(_ lines: [TranscriptLine]) -> [Turn] {
        var result = [Turn]()
        var recent = [String:Double]()
        let sorted = lines.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        for (i,line) in sorted.enumerated() {
            if Task.isCancelled { return [] }
            guard line.start.isFinite, line.end.isFinite, line.start >= 0, line.end > line.start,
                  let (topic,question) = topic(line.text) else { continue }
            let key = topic.rawValue + "|" + line.speaker
            if line.start - (recent[key] ?? -.infinity) < 8 { continue }
            recent[key] = line.start
            let following = i+1 < sorted.count ? sorted[i+1] : nil
            let continuation = following.flatMap { next -> TranscriptLine? in
                guard !line.speaker.isEmpty, next.speaker == line.speaker,
                      (0..<1.25).contains(next.start-line.end), next.end > next.start,
                      next.end - line.start <= 14, line.text.contains("?"),
                      !next.text.contains("?"), next.text.split(separator:" ").count >= 5,
                      i == 0 || sorted[i-1].end <= line.start else { return nil }
                return next
            }
            result.append(Turn(line:line,topic:topic,question:question,ordinal:i,continuation:continuation))
        }
        return result
    }

    static func prompt(_ label: ReactionLabel) -> String {
        switch label {
        case .frustrated, .annoyed: "Which part has been most difficult so far?"
        case .interested, .curious, .enthusiastic: "Which part would you like to explore first?"
        case .hesitant: "What still needs to be clear before you decide?"
        case .confused: "Which part should we walk through together?"
        case .bored: "What would be most useful to cover in the time left?"
        case .happy, .satisfied: "What worked well that you’d want to keep?"
        case .concerned: "Which risk should we address first?"
        case .skeptical: "What evidence would help you evaluate that claim?"
        case .surprised: "How does that compare with what you expected?"
        case .disappointed: "Where did this fall short of what you needed?"
        case .overwhelmed: "Should we pause and pick one priority to work through?"
        case .reassured: "What did that clarify, and what remains open?"
        case .relieved: "What changed for you just now?"
        case .hopeful: "What would a good outcome look like for your team?"
        case .confident: "What gives you confidence in that approach?"
        case .impatient: "Which decision should we get to first?"
        }
    }

    /// Restrict context to the actual replay window. Keep one pointer per
    /// lane so a long recording doesn't rescan its entire history per turn.
    static func build(turns: [Turn], roles: SearchRoles, observations: [ReplayMoment],
                      options: ReviewOptions, duration: Double, hasTranscript: Bool) -> [ReplayMoment] {
        let audio = options.audioContext ? observations.filter { $0.kind == .pause } : []
        let changes = options.visualContext ? observations.filter { $0.kind == .tilt || $0.kind == .movement || $0.kind == .posture } : []
        var ai = 0, vi = 0
        var result = [ReplayMoment]()
        for turn in turns {
            let line = turn.line, role = roles.role(for:line.speaker)
            let lead = role == .buyer ? "Buyer" : role == .seller ? "Seller" : "Transcript"
            let follow = role == .seller ? turn.continuation : nil
            let (title,ask) = turn.topic.coaching
            var cue = ReplayMoment(id:"coach-\(turn.ordinal)-\(line.start)-\(turn.topic.rawValue)", kind:.coaching,
                start:line.start, end:follow?.end ?? line.end,
                title:follow == nil ? title : "Leave room for an answer",
                detail:"“" + line.text + "”")
            guard let span = cue.replayRange(in:duration) else { continue }
            cue.source = lead + (turn.question ? " question" : " wording")
            cue.suggestion = follow == nil ? ask : "Pause after the question and let the other person take the next turn."
            if let follow {
                cue.context.append(String(format:"Same speaker continues %.1f s later",follow.start-line.end))
                cue.detail += "   “" + follow.text + "”"
            }
            while ai < audio.count && audio[ai].start < line.start { ai += 1 }
            if ai < audio.count, audio[ai].start <= line.end + 1.5, audio[ai].end <= span.upperBound {
                cue.context.append(String(format:"%.1f s pause in the mix",audio[ai].end-audio[ai].start))
            }
            while vi < changes.count && changes[vi].start < line.start { vi += 1 }
            var j = vi
            while j < changes.count && changes[j].start <= line.end + 1.5 {
                let evidence = changes[j]
                if evidence.end <= span.upperBound, let id = evidence.track {
                    cue.context.append("Watch Person \(id) at " + HUDTime.clock(evidence.start))
                    cue.traceDetail = evidence.title + " · " + evidence.detail
                    if follow == nil && role == .seller && evidence.motion == .headNod {
                        cue.suggestion = "Check in before moving on. " + ask
                    }
                    break
                }
                j += 1
            }
            result.append(cue)
        }
        // A listening prompt can also come from a visible response near a
        // measured quiet interval. Require both sources and avoid repeating
        // an already-covered turn. Never infer agreement or an objection.
        var changeIndex = 0, covered = 0, prior = -Double.infinity
        let spans = result.compactMap { $0.replayRange(in:duration) }
        for pause in audio where pause.start-prior >= 25 && pause.end-pause.start < 8 {
            while covered < spans.count && spans[covered].upperBound < pause.start { covered += 1 }
            if covered < spans.count && spans[covered].lowerBound <= pause.end { continue }
            while changeIndex < changes.count && changes[changeIndex].start < pause.start-1.5 { changeIndex += 1 }
            var index = changeIndex
            while index < changes.count && changes[index].start <= pause.end {
                let movement = changes[index]
                index += 1
                guard let track = movement.track, movement.end >= pause.start-0.35,
                      movement.end < pause.end+1.5, movement.kind == .tilt ||
                      movement.motion == .headNod || movement.motion == .headShake || movement.motion == .lean
                else { continue }
                var cue = ReplayMoment(id:"response-"+pause.id, kind:.coaching,
                    start:min(pause.start,movement.start), end:max(pause.end,movement.end),
                    title:"Check how the point landed",
                    detail:String(format:"Watch Person %d around the %.1f s pause in the conversation.",track,pause.end-pause.start))
                guard cue.replayRange(in:duration) != nil else { continue }
                cue.source = "Listening practice"
                cue.traceDetail = movement.title + " · " + movement.detail
                cue.suggestion = movement.motion == .headNod
                  ? "Confirm in words. What would you want to do next?"
                  : "What fits your situation, and what would you change?"
                result.append(cue)
                prior = pause.start
                break
            }
        }
        // Keep raw landmark events in Observations. A sustained, calibrated
        // visible change can stand on its own, even before a transcript arrives.
        var lastSmile = [Int: Double]()
        for cue in observations {
            if options.showReactions && options.visualContext, cue.motion == .smileShape,
               let id = cue.track, cue.start - (lastSmile[id] ?? -.infinity) >= 10 {
                var moment = cue
                moment.source = "Person \(id) · Visible change"
                moment.suggestion = "Listen to the reply. What did they say about the point you just made?"
                result.append(moment)
                lastSmile[id] = cue.start
            }
            if cue.kind == .note && (options.showReactions || cue.id.hasPrefix("b-")) { result.append(cue) }
            if cue.kind == .wording && options.showReactions { result.append(cue) }
        }
        // Without captions, the mix can still identify a practice interval.
        // Never ascribe the pause to a particular person.
        if !hasTranscript {
            var prior = -Double.infinity
            let paired = Set(result.filter { $0.id.hasPrefix("response-") }.map(\.id))
            for pause in audio where pause.start-prior >= 30 && pause.end-pause.start < 8 {
                if paired.contains("response-"+pause.id) { prior = pause.start; continue }
                var cue = ReplayMoment(id:"practice-"+pause.id,kind:.coaching,start:pause.start,end:pause.end,
                    title:"Review the handoff",detail:pause.title + " in the meeting audio.")
                cue.source = "Listening practice"
                cue.suggestion = "Who spoke next? Check whether the other person had space to answer."
                result.append(cue)
                prior = pause.start
            }
        }
        return result.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
    }
}
