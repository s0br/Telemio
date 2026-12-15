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

    @inline(__always)
    private static func eqBytes(_ p: UnsafePointer<UInt8>, _ len: Int, _ lit: StaticString) -> Bool {
        guard len == lit.utf8CodeUnitCount else { return false }
        let q = lit.utf8Start
        for i in 0..<len where p[i] != q[i] { return false }
        return true
    }

    @inline(__always)
    private static func matchAt(_ base: UnsafePointer<UInt8>, _ n: Int, _ idx: Int, _ lit: StaticString) -> Bool {
        let m = lit.utf8CodeUnitCount
        guard idx &+ m <= n else { return false }
        let q = lit.utf8Start
        for k in 0..<m where base[idx &+ k] != q[k] { return false }
        return true
    }

    @inline(__always)
    private static func isASCIIBytePresent(_ s: String, _ byte: UInt8) -> Bool {
        var copy = s
        return copy.withUTF8 { buf in
            for b in buf where b == byte { return true }
            return false
        }
    }

    @inline(__always)
    private static func hasAtLeastFiveSpaceSplitWords(_ s: String) -> Bool {
        var copy = s
        return copy.withUTF8 { buf in
            let n = buf.count
            var words = 0
            var inWord = false
            for i in 0..<n {
                if buf[i] == 0x20 {
                    inWord = false
                } else if !inWord {
                    inWord = true
                    words &+= 1
                    if words >= 5 { return true }
                }
            }
            return false
        }
    }

    private static func topic(_ text: String) -> (Topic,Bool)? {
        var copy = text
        // Fast zero-alloc ASCII path: lowercases onto stack buffer and computes both the
        // 16-bit word-group mask and 10-bit phrase-group mask without String/Set allocations.
        let asciiResult: (handled: Bool, value: (Topic, Bool)?) = copy.withUTF8 { rawBuf in
            let n = rawBuf.count
            guard let rawBase = rawBuf.baseAddress else { return (true, nil) }
            for i in 0..<n where rawBase[i] >= 0x80 { return (false, nil) }
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, n)) { lowerBuf in
                let base = lowerBuf.baseAddress!
                var hasQMark = false
                var hasDollar = false
                for i in 0..<n {
                    let b = rawBase[i]
                    if b == 0x22 { return (true, nil) } // `"` always excluded
                    if b == 0x3F { hasQMark = true }
                    else if b == 0x24 { hasDollar = true }
                    base[i] = (b >= 65 && b <= 90) ? (b &+ 32) : b
                }

                // Pass 1: tokenize into word groups (exact match for `!isLetter && !isNumber && != "'"`)
                var wordMask: UInt16 = 0
                var tokenCount = 0
                var questionStart = false
                var i = 0
                while i < n {
                    let b = base[i]
                    if !((b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 0x27) {
                        i &+= 1
                        continue
                    }
                    let start = i
                    i &+= 1
                    while i < n {
                        let c = base[i]
                        if !((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 0x27) { break }
                        i &+= 1
                    }
                    let len = i &- start
                    let p = base + start
                    if tokenCount == 0 {
                        switch len {
                        case 2: questionStart = eqBytes(p, 2, "do") || eqBytes(p, 2, "is")
                        case 3: questionStart = eqBytes(p, 3, "why") || eqBytes(p, 3, "how") || eqBytes(p, 3, "who") ||
                                                eqBytes(p, 3, "can") || eqBytes(p, 3, "are")
                        case 4: questionStart = eqBytes(p, 4, "what") || eqBytes(p, 4, "when") || eqBytes(p, 4, "does")
                        case 5: questionStart = eqBytes(p, 5, "where") || eqBytes(p, 5, "which") || eqBytes(p, 5, "could") || eqBytes(p, 5, "would")
                        default: break
                        }
                    }
                    tokenCount &+= 1
                    switch len {
                    case 3:
                        if eqBytes(p, 3, "fee") { wordMask |= 1 << 1 }
                        else if eqBytes(p, 3, "poc") { wordMask |= 1 << 4 }
                        else if eqBytes(p, 3, "use") { wordMask |= 1 << 11 }
                        else if eqBytes(p, 3, "roi") { wordMask |= 1 << 12 }
                        else if eqBytes(p, 3, "mau") || eqBytes(p, 3, "dau") { wordMask |= 1 << 13 }
                        else if eqBytes(p, 3, "kpi") { wordMask |= 1 << 14 }
                    case 4:
                        if eqBytes(p, 4, "need") || eqBytes(p, 4, "must") || eqBytes(p, 4, "want") ||
                           eqBytes(p, 4, "send") || eqBytes(p, 4, "book") || eqBytes(p, 4, "i'll") { wordMask |= 1 << 0 }
                        else if eqBytes(p, 4, "cost") || eqBytes(p, 4, "fees") { wordMask |= 1 << 1 }
                        else if eqBytes(p, 4, "high") { wordMask |= 1 << 2 }
                        else if eqBytes(p, 4, "demo") { wordMask |= 1 << 4 }
                        else if eqBytes(p, 4, "test") { wordMask |= 1 << 5 }
                        else if eqBytes(p, 4, "risk") { wordMask |= 1 << 7 }
                        else if eqBytes(p, 4, "late") || eqBytes(p, 4, "soon") || eqBytes(p, 4, "time") { wordMask |= 1 << 9 }
                        else if eqBytes(p, 4, "kpis") { wordMask |= 1 << 14 }
                    case 5:
                        if eqBytes(p, 5, "needs") || eqBytes(p, 5, "ready") || eqBytes(p, 5, "let's") || eqBytes(p, 5, "we'll") { wordMask |= 1 << 0 }
                        else if eqBytes(p, 5, "price") || eqBytes(p, 5, "costs") || eqBytes(p, 5, "quote") { wordMask |= 1 << 1 }
                        else if eqBytes(p, 5, "tight") { wordMask |= (1 << 2) | (1 << 9) }
                        else if eqBytes(p, 5, "pilot") || eqBytes(p, 5, "trial") { wordMask |= 1 << 4 }
                        else if eqBytes(p, 5, "legal") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 5, "issue") { wordMask |= 1 << 7 }
                        else if eqBytes(p, 5, "delay") { wordMask |= 1 << 9 }
                        else if eqBytes(p, 5, "using") { wordMask |= 1 << 15 }
                    case 6:
                        if eqBytes(p, 6, "budget") || eqBytes(p, 6, "prices") || eqBytes(p, 6, "afford") { wordMask |= 1 << 1 }
                        else if eqBytes(p, 6, "higher") { wordMask |= 1 << 2 }
                        else if eqBytes(p, 6, "policy") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 6, "launch") || eqBytes(p, 6, "deploy") { wordMask |= 1 << 8 }
                        else if eqBytes(p, 6, "vendor") { wordMask |= 1 << 10 }
                        else if eqBytes(p, 6, "metric") { wordMask |= 1 << 14 }
                    case 7:
                        if eqBytes(p, 7, "require") || eqBytes(p, 7, "looking") { wordMask |= 1 << 0 }
                        else if eqBytes(p, 7, "pricing") || eqBytes(p, 7, "cheaper") { wordMask |= 1 << 1 }
                        else if eqBytes(p, 7, "concern") { wordMask |= (1 << 2) | (1 << 7) }
                        else if eqBytes(p, 7, "problem") || eqBytes(p, 7, "limited") { wordMask |= 1 << 2 }
                        else if eqBytes(p, 7, "approve") || eqBytes(p, 7, "signoff") { wordMask |= 1 << 3 }
                        else if eqBytes(p, 7, "privacy") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 7, "blocker") || eqBytes(p, 7, "worried") { wordMask |= 1 << 7 }
                        else if eqBytes(p, 7, "rollout") { wordMask |= 1 << 8 }
                        else if eqBytes(p, 7, "delayed") { wordMask |= 1 << 9 }
                        else if eqBytes(p, 7, "already") { wordMask |= 1 << 11 }
                        else if eqBytes(p, 7, "payback") { wordMask |= 1 << 12 }
                        else if eqBytes(p, 7, "measure") || eqBytes(p, 7, "metrics") || eqBytes(p, 7, "success") { wordMask |= 1 << 14 }
                    case 8:
                        if eqBytes(p, 8, "requires") || eqBytes(p, 8, "schedule") { wordMask |= 1 << 0 }
                        else if eqBytes(p, 8, "discount") { wordMask |= 1 << 1 }
                        else if eqBytes(p, 8, "approval") || eqBytes(p, 8, "approver") || eqBytes(p, 8, "approves") { wordMask |= 1 << 3 }
                        else if eqBytes(p, 8, "evaluate") { wordMask |= (1 << 5) | (1 << 15) }
                        else if eqBytes(p, 8, "security") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 8, "timeline") || eqBytes(p, 8, "deadline") { wordMask |= 1 << 8 }
                        else if eqBytes(p, 8, "existing") { wordMask |= 1 << 11 }
                        else if eqBytes(p, 8, "adoption") { wordMask |= 1 << 13 }
                    case 9:
                        if eqBytes(p, 9, "expensive") { wordMask |= 1 << 1 }
                        else if eqBytes(p, 9, "integrate") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 9, "migration") { wordMask |= 1 << 8 }
                        else if eqBytes(p, 9, "switching") { wordMask |= 1 << 10 }
                        else if eqBytes(p, 9, "currently") { wordMask |= 1 << 11 }
                        else if eqBytes(p, 9, "retention") { wordMask |= 1 << 13 }
                        else if eqBytes(p, 9, "measuring") { wordMask |= 1 << 14 }
                    case 10:
                        if eqBytes(p, 10, "compliance") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 10, "onboarding") { wordMask |= 1 << 8 }
                        else if eqBytes(p, 10, "competitor") { wordMask |= 1 << 10 }
                        else if eqBytes(p, 10, "activation") { wordMask |= 1 << 13 }
                    case 11:
                        if eqBytes(p, 11, "procurement") { wordMask |= 1 << 3 }
                        else if eqBytes(p, 11, "integration") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 11, "competitors") || eqBytes(p, 11, "alternative") { wordMask |= 1 << 10 }
                    case 12:
                        if eqBytes(p, 12, "stakeholders") { wordMask |= 1 << 3 }
                        else if eqBytes(p, 12, "integrations") { wordMask |= 1 << 6 }
                        else if eqBytes(p, 12, "alternatives") { wordMask |= 1 << 10 }
                    case 14:
                        if eqBytes(p, 14, "implementation") { wordMask |= 1 << 8 }
                    default: break
                    }
                }
                guard tokenCount >= 2 else { return (true, nil) }

                // Pass 2: single-pass byte switch for all substring phrases (early-exits on exclusions)
                var phraseMask: UInt16 = 0
                for idx in 0..<n {
                    switch base[idx] {
                    case 97: // 'a'
                        if (phraseMask & (1 << 8)) == 0 && matchAt(base, n, idx, "active users") { phraseMask |= 1 << 8 }
                    case 98: // 'b'
                        if (phraseMask & (1 << 2)) == 0 && matchAt(base, n, idx, "beyond our budget") { phraseMask |= 1 << 2 }
                        if (phraseMask & (1 << 6)) == 0 && matchAt(base, n, idx, "book a call") { phraseMask |= 1 << 6 }
                    case 99: // 'c'
                        if (phraseMask & (1 << 2)) == 0 && (matchAt(base, n, idx, "can't afford") || matchAt(base, n, idx, "cannot afford")) { phraseMask |= 1 << 2 }
                        if (phraseMask & (1 << 6)) == 0 && matchAt(base, n, idx, "can we meet") { phraseMask |= 1 << 6 }
                        if (phraseMask & (1 << 7)) == 0 && matchAt(base, n, idx, "costing us") { phraseMask |= 1 << 7 }
                        if (phraseMask & (1 << 8)) == 0 && matchAt(base, n, idx, "customer usage") { phraseMask |= 1 << 8 }
                        if (phraseMask & (1 << 9)) == 0 && matchAt(base, n, idx, "challenge is") { phraseMask |= 1 << 9 }
                    case 100: // 'd'
                        if (phraseMask & (1 << 2)) == 0 && matchAt(base, n, idx, "don't have the budget") { phraseMask |= 1 << 2 }
                        if (phraseMask & (1 << 5)) == 0 && (matchAt(base, n, idx, "decision maker") || matchAt(base, n, idx, "decision process")) { phraseMask |= 1 << 5 }
                    case 102: // 'f'
                        if matchAt(base, n, idx, "for example, if") { return (true, nil) }
                        if (phraseMask & (1 << 6)) == 0 && (matchAt(base, n, idx, "follow up") || matchAt(base, n, idx, "follow-up")) { phraseMask |= 1 << 6 }
                    case 104: // 'h'
                        if matchAt(base, n, idx, "hypothetically") || matchAt(base, n, idx, "he said") { return (true, nil) }
                        if matchAt(base, n, idx, "how much") {
                            phraseMask |= 1 << 4
                            if matchAt(base, n, idx, "how much time") { phraseMask |= (1 << 3) | (1 << 7) }
                            else if matchAt(base, n, idx, "how much longer") { phraseMask |= 1 << 3 }
                        }
                        if (phraseMask & (1 << 7)) == 0 && (matchAt(base, n, idx, "hours a week") || matchAt(base, n, idx, "hours per week") || matchAt(base, n, idx, "hours a day")) { phraseMask |= 1 << 7 }
                        if (phraseMask & (1 << 9)) == 0 && (matchAt(base, n, idx, "having trouble") || matchAt(base, n, idx, "hardest part") || matchAt(base, n, idx, "holding us back")) { phraseMask |= 1 << 9 }
                    case 105: // 'i'
                        if matchAt(base, n, idx, "imagine if") || matchAt(base, n, idx, "isn't too expensive") || matchAt(base, n, idx, "isn't a concern") { return (true, nil) }
                    case 108: // 'l'
                        if matchAt(base, n, idx, "let's say") { return (true, nil) }
                    case 109: // 'm'
                        if (phraseMask & (1 << 6)) == 0 && (matchAt(base, n, idx, "meet next") || matchAt(base, n, idx, "meet on")) { phraseMask |= 1 << 6 }
                    case 110: // 'n'
                        if matchAt(base, n, idx, "not a problem") || matchAt(base, n, idx, "not an issue") ||
                           matchAt(base, n, idx, "no concerns") || matchAt(base, n, idx, "not too expensive") ||
                           matchAt(base, n, idx, "no longer a concern") || matchAt(base, n, idx, "no budget constraints") ||
                           matchAt(base, n, idx, "not a concern") || matchAt(base, n, idx, "not worried") ||
                           matchAt(base, n, idx, "no issues with") || matchAt(base, n, idx, "no problem with") { return (true, nil) }
                        if (phraseMask & (1 << 2)) == 0 && matchAt(base, n, idx, "no budget") { phraseMask |= 1 << 2 }
                        if (phraseMask & (1 << 6)) == 0 && matchAt(base, n, idx, "next step") { phraseMask |= 1 << 6 } // also covers "next steps"
                    case 111: // 'o'
                        if (phraseMask & (1 << 2)) == 0 && (matchAt(base, n, idx, "over budget") || matchAt(base, n, idx, "out of budget") || matchAt(base, n, idx, "outside our budget")) { phraseMask |= 1 << 2 }
                        if (phraseMask & (1 << 5)) == 0 && (matchAt(base, n, idx, "our cfo") || matchAt(base, n, idx, "our board")) { phraseMask |= 1 << 5 }
                        if (phraseMask & (1 << 9)) == 0 && matchAt(base, n, idx, "our biggest") { phraseMask |= 1 << 9 }
                    case 112: // 'p'
                        if matchAt(base, n, idx, "pretend that") { return (true, nil) }
                        if (phraseMask & (1 << 4)) == 0 && matchAt(base, n, idx, "per seat") { phraseMask |= 1 << 4 }
                        if (phraseMask & (1 << 9)) == 0 && (matchAt(base, n, idx, "problem is") || matchAt(base, n, idx, "pain point")) { phraseMask |= 1 << 9 }
                    case 114: // 'r'
                        if (phraseMask & (1 << 7)) == 0 && matchAt(base, n, idx, "return on investment") { phraseMask |= 1 << 7 }
                    case 115: // 's'
                        if matchAt(base, n, idx, "she said") || matchAt(base, n, idx, "someone said") { return (true, nil) }
                        if (phraseMask & (1 << 5)) == 0 && (matchAt(base, n, idx, "sign off") || matchAt(base, n, idx, "sign-off") || matchAt(base, n, idx, "signs off")) { phraseMask |= 1 << 5 }
                        if (phraseMask & (1 << 6)) == 0 && (matchAt(base, n, idx, "send the invite") || matchAt(base, n, idx, "send a proposal") ||
                            matchAt(base, n, idx, "send the proposal") || matchAt(base, n, idx, "schedule a call") ||
                            matchAt(base, n, idx, "set up a meeting") || matchAt(base, n, idx, "schedule a meeting")) { phraseMask |= 1 << 6 }
                        if (phraseMask & (1 << 7)) == 0 && matchAt(base, n, idx, "saving us") { phraseMask |= 1 << 7 }
                        if (phraseMask & (1 << 8)) == 0 && matchAt(base, n, idx, "started using") { phraseMask |= 1 << 8 }
                        if (phraseMask & (1 << 9)) == 0 && (matchAt(base, n, idx, "struggling with") || matchAt(base, n, idx, "struggle with") || matchAt(base, n, idx, "slowing us down")) { phraseMask |= 1 << 9 }
                    case 116: // 't'
                        if matchAt(base, n, idx, "they said") { return (true, nil) }
                        if (phraseMask & (1 << 2)) == 0 && (matchAt(base, n, idx, "too expensive") || matchAt(base, n, idx, "too costly") || matchAt(base, n, idx, "too high for us")) { phraseMask |= 1 << 2 }
                        if (phraseMask & (1 << 9)) == 0 && matchAt(base, n, idx, "takes too long") { phraseMask |= 1 << 9 }
                    case 119: // 'w'
                        if (phraseMask & (1 << 5)) == 0 && matchAt(base, n, idx, "who decides") { phraseMask |= 1 << 5 }
                        if (phraseMask & (1 << 9)) == 0 && (matchAt(base, n, idx, "what's stopping") || matchAt(base, n, idx, "what would change")) { phraseMask |= 1 << 9 }
                    case 121: // 'y'
                        if matchAt(base, n, idx, "you said") { return (true, nil) }
                    default: break
                    }
                }

                let question = hasQMark || questionStart
                let action = (wordMask & (1 << 0)) != 0
                if !question && (phraseMask & (1 << 2)) != 0 { return (true, (.budget, question)) }
                if (phraseMask & (1 << 3)) == 0 && ((wordMask & (1 << 1)) != 0 || (phraseMask & (1 << 4)) != 0) {
                    if question || action || (wordMask & (1 << 2)) != 0 || hasDollar { return (true, (.price, question)) }
                }
                if (wordMask & (1 << 3)) != 0 || (phraseMask & (1 << 5)) != 0 { return (true, (.decision, question)) }
                if (phraseMask & (1 << 6)) != 0 { return (true, (.next, question)) }
                if (wordMask & (1 << 4)) != 0 && (question || action || (wordMask & (1 << 5)) != 0) { return (true, (.trial, question)) }
                if (wordMask & (1 << 6)) != 0 && (question || action || (wordMask & (1 << 7)) != 0) { return (true, (.risk, question)) }
                if (wordMask & (1 << 8)) != 0 && (question || action || (wordMask & (1 << 9)) != 0) { return (true, (.rollout, question)) }
                if (wordMask & (1 << 10)) != 0 && (question || action || (wordMask & (1 << 11)) != 0) { return (true, (.alternative, question)) }
                if (phraseMask & (1 << 7)) != 0 || (wordMask & (1 << 12)) != 0 { return (true, (.returnValue, question)) }
                if (wordMask & (1 << 13)) != 0 || (phraseMask & (1 << 8)) != 0 { return (true, (.adoption, question)) }
                if (wordMask & (1 << 14)) != 0 && (question || action || (wordMask & (1 << 15)) != 0) { return (true, (.evaluation, question)) }
                if (phraseMask & (1 << 9)) != 0 { return (true, (.discovery, question)) }
                return (true, nil)
            }
        }
        if asciiResult.handled { return asciiResult.value }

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

    private struct RecentKey: Hashable {
        let topic: Topic
        let speaker: String
    }

    static func turns(_ lines: [TranscriptLine]) -> [Turn] {
        var result = [Turn]()
        var recent = [RecentKey: Double]()
        var isSorted = true
        if lines.count > 1 {
            for k in 1..<lines.count {
                let a = lines[k &- 1], b = lines[k]
                if b.start < a.start || (b.start == a.start && b.end < a.end) {
                    isSorted = false
                    break
                }
            }
        }
        let sorted = isSorted ? lines : lines.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        let n = sorted.count
        for i in 0..<n {
            if (i & 31) == 0 && Task.isCancelled { return [] }
            let line = sorted[i]
            guard line.start.isFinite, line.end.isFinite, line.start >= 0, line.end > line.start,
                  let (topic,question) = topic(line.text) else { continue }
            let key = RecentKey(topic: topic, speaker: line.speaker)
            if line.start - (recent[key] ?? -.infinity) < 8 { continue }
            recent[key] = line.start
            var continuation: TranscriptLine? = nil
            if i &+ 1 < n {
                let next = sorted[i &+ 1]
                if !line.speaker.isEmpty && next.speaker == line.speaker &&
                   next.start >= line.end && next.start - line.end < 1.25 &&
                   next.end > next.start && next.end - line.start <= 14 &&
                   isASCIIBytePresent(line.text, 0x3F) &&
                   !isASCIIBytePresent(next.text, 0x3F) &&
                   hasAtLeastFiveSpaceSplitWords(next.text) &&
                   (i == 0 || sorted[i &- 1].end <= line.start) {
                    continuation = next
                }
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
