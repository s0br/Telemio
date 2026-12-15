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

        var text: String { ConversationNudge.normalizeText(line.text) }
    }

    @inline(__always)
    fileprivate static func isAllASCII(_ s: String) -> Bool {
        var copy = s
        return copy.withUTF8 { buf in
            for b in buf where b >= 0x80 { return false }
            return true
        }
    }

    @inline(__always)
    fileprivate static func hasNonWhitespace(_ s: String) -> Bool {
        if s.isEmpty { return false }
        var copy = s
        let asciiResult: Int = copy.withUTF8 { buf in
            var hasNonWS = false
            for b in buf {
                if b >= 0x80 { return -1 }
                if !(b == 0x20 || (b >= 0x09 && b <= 0x0D)) { hasNonWS = true }
            }
            return hasNonWS ? 1 : 0
        }
        if asciiResult >= 0 { return asciiResult == 1 }
        return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @inline(__always)
    fileprivate static func normalizeText(_ raw: String) -> String {
        var copy = raw
        let ascii: String? = copy.withUTF8 { buf in
            let n = buf.count
            for i in 0..<n where buf[i] >= 0x80 { return nil }
            return String(unsafeUninitializedCapacity: n) { dst in
                var outLen = 0
                var inSpace = true
                for i in 0..<n {
                    let b = buf[i]
                    if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                        if !inSpace {
                            dst[outLen] = 0x20
                            outLen &+= 1
                            inSpace = true
                        }
                    } else {
                        dst[outLen] = (b >= 65 && b <= 90) ? (b &+ 32) : b
                        outLen &+= 1
                        inSpace = false
                    }
                }
                if outLen > 0 && dst[outLen &- 1] == 0x20 { outLen &-= 1 }
                return outLen
            }
        }
        if let ascii { return ascii }
        return raw.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func choose(lines: [TranscriptLine], sellers: Set<String>, buyers: Set<String>,
                       at now: Double) -> Self? {
        guard now.isFinite, now >= 0, !buyers.isEmpty, !Task.isCancelled else { return nil }
        var team = Set<String>()
        team.reserveCapacity(sellers.count)
        var clients = Set<String>()
        clients.reserveCapacity(buyers.count)
        var speakerKeys = [String]()
        var speakerVals = [String?]()
        speakerKeys.reserveCapacity(sellers.count + buyers.count + 4)
        speakerVals.reserveCapacity(sellers.count + buyers.count + 4)
        for s in sellers {
            let id = speakerID(s)
            speakerKeys.append(s)
            speakerVals.append(id)
            if let id { team.insert(id) }
        }
        for b in buyers {
            let id = speakerID(b)
            speakerKeys.append(b)
            speakerVals.append(id)
            if let id { clients.insert(id) }
        }
        guard !clients.isEmpty else { return nil }
        var recent = [TranscriptLine]()
        recent.reserveCapacity(min(lines.count, 120))
        var isSorted = true
        var lastStart = -Double.infinity
        for line in lines where line.start.isFinite && line.start >= 0 && line.end.isFinite &&
                line.end > line.start && line.end <= now && now - line.end <= 150 {
            // CoachStream supplies at most 80 turns. Abstain on abnormal density.
            guard recent.count < 120 else { return nil }
            if line.start < lastStart { isSorted = false }
            lastStart = line.start
            recent.append(line)
        }
        if Task.isCancelled { return nil }
        if !isSorted { recent.sort { $0.start < $1.start } }

        // A gap, disputed label, blank caption or overlapping revision breaks
        // continuity for both topic matching and participation counts.
        var turns = [Turn]()
        turns.reserveCapacity(recent.count)
        var speakerDict: [String: String?]? = nil
        var end = -Double.infinity
        let recentCount = recent.count
        for i in 0..<recentCount {
            let line = recent[i]
            if line.start - end > 30 { turns.removeAll(keepingCapacity: true) }
            defer { end = max(end, line.end) }
            guard line.start >= end, i + 1 == recentCount || recent[i + 1].start >= line.end,
                  line.text.utf8.count <= 4096, hasNonWhitespace(line.text) else {
                turns.removeAll(keepingCapacity: true)
                continue
            }
            let cachedID: String?
            if var dict = speakerDict {
                if let hit = dict[line.speaker] {
                    cachedID = hit
                } else {
                    let computed = speakerID(line.speaker)
                    dict[line.speaker] = computed
                    speakerDict = dict
                    cachedID = computed
                }
            } else {
                var found = false
                var foundVal: String? = nil
                let nKeys = speakerKeys.count
                for k in 0..<nKeys {
                    if speakerKeys[k] == line.speaker {
                        found = true
                        foundVal = speakerVals[k]
                        break
                    }
                }
                if found {
                    cachedID = foundVal
                } else {
                    let computed = speakerID(line.speaker)
                    if nKeys < 12 {
                        speakerKeys.append(line.speaker)
                        speakerVals.append(computed)
                    } else {
                        var dict = [String: String?](minimumCapacity: nKeys + 4)
                        for k in 0..<nKeys { dict[speakerKeys[k]] = speakerVals[k] }
                        dict[line.speaker] = computed
                        speakerDict = dict
                    }
                    cachedID = computed
                }
            }
            guard let id = cachedID else {
                turns.removeAll(keepingCapacity: true)
                continue
            }
            let inTeam = team.contains(id)
            let inClients = clients.contains(id)
            guard inTeam != inClients,
                  id != "buyer" || clients == ["buyer"], (id != "me" && id != "seller") || inTeam else {
                turns.removeAll(keepingCapacity: true)
                continue
            }
            turns.append(Turn(line: line, id: id, seller: inTeam))
        }
        guard let last = turns.last, now - last.line.end <= 18,
              let i = turns.lastIndex(where: { !$0.seller }), !Task.isCancelled else { return nil }
        let buyer = turns[i]
        let buyerText = buyer.text
        if now - buyer.line.end <= 18, let current = issue(buyer, text: buyerText) {
            let subject = current.topic.rawValue
            if last.seller {
                guard current.direct, i == turns.count - 2, pivot(last, awayFrom: current.topic) else { return nil }
                return Self(kind: .unanswered, line: buyer.line, title: "Come back to \(subject)",
                            reason: "The topic shifted just after a buyer asked about \(subject).",
                            question: "Can I go back to your question about \(subject)?")
            }
            guard let j = turns[..<i].lastIndex(where: { !$0.seller }),
                  turns[j].id == buyer.id, buyer.line.end - turns[j].line.end <= 60 else { return nil }
            let prevBuyerText = turns[j].text
            if i == j + 1 {
                // Adjacent fragments and nearby verbatim repeats may be caption artifacts.
                let gap = buyer.line.start - turns[j].line.end
                guard gap >= 2, gap >= 8 || buyerText != prevBuyerText else { return nil }
            } else {
                guard i == j + 2, pivot(turns[j + 1], awayFrom: current.topic) else { return nil }
            }
            guard issue(turns[j], text: prevBuyerText)?.topic == current.topic else { return nil }
            return Self(kind: .recurring, line: buyer.line, title: "Come back to \(subject)",
                        reason: buyer.id == "buyer" ? "Two buyer turns raised \(subject)." :
                            "The same buyer raised \(subject) twice.", question: current.topic.followUp)
        }
        guard clients.count > 1 else { return nil }
        let text = last.seller ? last.text : buyerText
        guard !containsASCIIByte(text, 0x3F), !matchesDirect(text), !matchesOptOut(text), !matchesDeferQuestion(text) else { return nil }
        return invitation(turns, at: now)
    }

    /// Confirmed live quotes have the roles Buyer and Me. Neither is a name.
    private static func speakerID(_ speaker: String) -> String? {
        guard speaker.utf8.count <= 128 else { return nil }
        var copy = speaker
        let asciiResult: (found: Bool, id: String?) = copy.withUTF8 { buf in
            let n = buf.count
            for i in 0..<n where buf[i] >= 0x80 { return (false, nil) }
            var s = 0
            var e = n
            while s < e && (buf[s] == 0x20 || (buf[s] >= 0x09 && buf[s] <= 0x0D)) { s &+= 1 }
            while e > s {
                let b = buf[e &- 1]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) { e &-= 1 } else { break }
            }
            let len = e &- s
            guard len > 0 else { return (true, nil) }
            let id = String(unsafeUninitializedCapacity: len) { dst in
                for i in 0..<len {
                    let b = buf[s &+ i]
                    dst[i] = (b >= 65 && b <= 90) ? (b &+ 32) : b
                }
                return len
            }
            var idCopy = id
            let accepted: Bool = idCopy.withUTF8 { ib in
                let m = ib.count
                var ws = 0
                while ws < m && !(ib[ws] >= 97 && ib[ws] <= 122) { ws &+= 1 }
                guard ws < m else { return false }
                var we = ws
                while we < m && (ib[we] >= 97 && ib[we] <= 122) { we &+= 1 }
                let wLen = we &- ws
                let p = ib.baseAddress! + ws
                if eqWord(p, wLen, "buyer") || eqWord(p, wLen, "me") || eqWord(p, wLen, "seller") {
                    return ws == 0 && we == m
                }
                if isExcludedSpeakerWord(p, wLen) { return false }
                if m == 3 && ib[0] == 110 && ib[1] == 47 && ib[2] == 97 { return false } // "n/a"
                return true
            }
            return (true, accepted ? id : nil)
        }
        if asciiResult.found { return asciiResult.id }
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

    @inline(__always)
    private static func eqWord(_ p: UnsafePointer<UInt8>, _ len: Int, _ lit: StaticString) -> Bool {
        guard len == lit.utf8CodeUnitCount else { return false }
        let q = lit.utf8Start
        for i in 0..<len {
            if p[i] != q[i] { return false }
        }
        return true
    }

    @inline(__always)
    private static func isExcludedSpeakerWord(_ p: UnsafePointer<UInt8>, _ len: Int) -> Bool {
        switch len {
        case 2: return eqWord(p, 2, "na")
        case 4: return eqWord(p, 4, "host") || eqWord(p, 4, "live") || eqWord(p, 4, "self") || eqWord(p, 4, "none")
        case 5: return eqWord(p, 5, "guest") || eqWord(p, 5, "local") || eqWord(p, 5, "other") || eqWord(p, 5, "agent") || eqWord(p, 5, "track")
        case 6: return eqWord(p, 6, "remote") || eqWord(p, 6, "client") || eqWord(p, 6, "caller") || eqWord(p, 6, "person") || eqWord(p, 6, "system")
        case 7: return eqWord(p, 7, "unknown") || eqWord(p, 7, "unnamed") || eqWord(p, 7, "speaker") || eqWord(p, 7, "caption") || eqWord(p, 7, "channel")
        case 8: return eqWord(p, 8, "observer") || eqWord(p, 8, "attendee") || eqWord(p, 8, "customer")
        case 9: return eqWord(p, 9, "anonymous") || eqWord(p, 9, "presenter") || eqWord(p, 9, "moderator") || eqWord(p, 9, "candidate")
        case 10: return eqWord(p, 10, "unassigned")
        case 11: return eqWord(p, 11, "participant") || eqWord(p, 11, "interviewer")
        case 12: return eqWord(p, 12, "unidentified")
        default: return false
        }
    }
}

private extension ConversationNudge {
    @inline(__always)
    static func isRegexWord(_ b: UInt8) -> Bool {
        (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 95
    }

    @inline(__always)
    static func eqBytes(_ p: UnsafePointer<UInt8>, _ len: Int, _ lit: StaticString) -> Bool {
        guard len == lit.utf8CodeUnitCount else { return false }
        let q = lit.utf8Start
        for i in 0..<len {
            if p[i] != q[i] { return false }
        }
        return true
    }

    @inline(__always)
    static func matchesSuffixWord(_ base: UnsafePointer<UInt8>, _ total: Int, _ offset: Int, _ lit: StaticString) -> Bool {
        let m = lit.utf8CodeUnitCount
        let end = offset &+ m
        guard end <= total else { return false }
        let q = lit.utf8Start
        for i in 0..<m {
            if base[offset &+ i] != q[i] { return false }
        }
        return end == total || !isRegexWord(base[end])
    }

    @inline(__always)
    static func matchesPrefixWord(_ base: UnsafePointer<UInt8>, _ total: Int, _ lit: StaticString) -> Bool {
        let m = lit.utf8CodeUnitCount
        guard m <= total else { return false }
        let q = lit.utf8Start
        for i in 0..<m {
            if base[i] != q[i] { return false }
        }
        return m == total || !isRegexWord(base[m])
    }

    @inline(__always)
    static func containsASCIIByte(_ s: String, _ byte: UInt8) -> Bool {
        var copy = s
        return copy.withUTF8 { buf in
            for b in buf where b == byte { return true }
            return false
        }
    }

    @inline(__always)
    static func containsSubstr(_ base: UnsafePointer<UInt8>, _ total: Int, _ lit: StaticString) -> Bool {
        let m = lit.utf8CodeUnitCount
        guard m <= total else { return false }
        let q = lit.utf8Start
        let first = q[0]
        let limit = total &- m
        var i = 0
        while i <= limit {
            if base[i] == first {
                var j = 1
                while j < m && base[i &+ j] == q[j] { j &+= 1 }
                if j == m { return true }
            }
            i &+= 1
        }
        return false
    }

    @inline(__always)
    static func containsASCIISubstr(_ s: String, _ lit: StaticString) -> Bool {
        var copy = s
        return copy.withUTF8 { buf in
            guard let base = buf.baseAddress else { return false }
            return containsSubstr(base, buf.count, lit)
        }
    }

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

        static func matchesMask(_ text: String) -> UInt8 {
            var copy = text
            let asciiMask: Int = copy.withUTF8 { buf in
                let n = buf.count
                guard let base = buf.baseAddress else { return 0 }
                for i in 0..<n where base[i] >= 0x80 { return -1 }
                var mask: UInt8 = 0
                var i = 0
                while i < n {
                    let b = base[i]
                    if !((b >= 97 && b <= 122) || (b >= 48 && b <= 57)) {
                        i &+= 1
                        continue
                    }
                    let start = i
                    i &+= 1
                    while i < n {
                        let c = base[i]
                        if !((c >= 97 && c <= 122) || (c >= 48 && c <= 57)) { break }
                        i &+= 1
                    }
                    let len = i &- start
                    let p = base + start
                    switch len {
                    case 3:
                        if eqBytes(p, 3, "fee") { mask |= 1 << 0 }
                        else if eqBytes(p, 3, "sso") { mask |= 1 << 1 }
                    case 4:
                        if eqBytes(p, 4, "cost") || eqBytes(p, 4, "fees") { mask |= 1 << 0 }
                        else if eqBytes(p, 4, "soc2") || eqBytes(p, 4, "gdpr") { mask |= 1 << 1 }
                        else if eqBytes(p, 4, "demo") { mask |= 1 << 7 }
                    case 5:
                        if eqBytes(p, 5, "costs") || eqBytes(p, 5, "price") || eqBytes(p, 5, "quote") { mask |= 1 << 0 }
                        else if eqBytes(p, 5, "hipaa") { mask |= 1 << 1 }
                        else if eqBytes(p, 5, "setup") { mask |= 1 << 2 }
                        else if eqBytes(p, 5, "pilot") || eqBytes(p, 5, "trial") { mask |= 1 << 6 }
                    case 6:
                        if eqBytes(p, 6, "prices") || eqBytes(p, 6, "budget") || eqBytes(p, 6, "pricey") ||
                            eqBytes(p, 6, "costly") || eqBytes(p, 6, "afford") { mask |= 1 << 0 }
                        else if eqBytes(p, 6, "timing") { mask |= 1 << 5 }
                    case 7:
                        if eqBytes(p, 7, "pricing") || eqBytes(p, 7, "funding") { mask |= 1 << 0 }
                        else if eqBytes(p, 7, "privacy") { mask |= 1 << 1 }
                        else if eqBytes(p, 7, "rollout") { mask |= 1 << 2 }
                        else if eqBytes(p, 7, "approve") || eqBytes(p, 7, "signoff") { mask |= 1 << 4 }
                        else if eqBytes(p, 7, "renewal") { mask |= 1 << 5 }
                    case 8:
                        if eqBytes(p, 8, "discount") { mask |= 1 << 0 }
                        else if eqBytes(p, 8, "security") { mask |= 1 << 1 }
                        else if eqBytes(p, 8, "approval") || eqBytes(p, 8, "approves") { mask |= 1 << 4 }
                        else if eqBytes(p, 8, "timeline") || eqBytes(p, 8, "deadline") { mask |= 1 << 5 }
                    case 9:
                        if eqBytes(p, 9, "expensive") { mask |= 1 << 0 }
                        else if eqBytes(p, 9, "migration") { mask |= 1 << 2 }
                        else if eqBytes(p, 9, "integrate") { mask |= 1 << 3 }
                    case 10:
                        if eqBytes(p, 10, "affordable") { mask |= 1 << 0 }
                        else if eqBytes(p, 10, "encryption") || eqBytes(p, 10, "compliance") { mask |= 1 << 1 }
                        else if eqBytes(p, 10, "deployment") || eqBytes(p, 10, "onboarding") { mask |= 1 << 2 }
                    case 11:
                        if eqBytes(p, 11, "integration") { mask |= 1 << 3 }
                        else if eqBytes(p, 11, "procurement") { mask |= 1 << 4 }
                    case 12:
                        if eqBytes(p, 12, "integrations") { mask |= 1 << 3 }
                    case 14:
                        if eqBytes(p, 14, "implementation") { mask |= 1 << 2 }
                    default: break
                    }
                }
                if (mask & (1 << 1)) == 0 && containsSubstr(base, n, "soc 2") { mask |= 1 << 1 }
                if (mask & (1 << 4)) == 0 && (containsSubstr(base, n, "sign off") || containsSubstr(base, n, "sign-off")) {
                    mask |= 1 << 4
                }
                if (mask & (1 << 0)) == 0 && (containsSubstr(base, n, "per seat") || containsSubstr(base, n, "per user")) {
                    mask |= 1 << 0
                }
                return Int(mask)
            }
            if asciiMask >= 0 { return UInt8(asciiMask) }
            var mask: UInt8 = 0
            for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                switch word {
                case "cost", "costs", "price", "prices", "pricing", "budget", "discount", "fee", "fees",
                     "expensive", "pricey", "costly", "afford", "affordable", "quote", "funding": mask |= 1 << 0
                case "security", "privacy", "encryption", "compliance", "sso", "soc2", "hipaa", "gdpr": mask |= 1 << 1
                case "implementation", "setup", "migration", "rollout", "deployment", "onboarding": mask |= 1 << 2
                case "integration", "integrations", "integrate": mask |= 1 << 3
                case "approval", "approve", "approves", "signoff", "procurement": mask |= 1 << 4
                case "timing", "timeline", "deadline", "renewal": mask |= 1 << 5
                case "pilot", "trial": mask |= 1 << 6
                case "demo": mask |= 1 << 7
                default: break
                }
            }
            if text.contains("soc 2") { mask |= 1 << 1 }
            if text.contains("sign off") || text.contains("sign-off") { mask |= 1 << 4 }
            if text.contains("per seat") || text.contains("per user") { mask |= 1 << 0 }
            return mask
        }

        @inline(__always)
        var bit: UInt8 {
            switch self {
            case .pricing: 1 << 0
            case .security: 1 << 1
            case .rollout: 1 << 2
            case .integrations: 1 << 3
            case .approval: 1 << 4
            case .timing: 1 << 5
            case .trials: 1 << 6
            case .demo: 1 << 7
            }
        }

        @inline(__always)
        static func first(in mask: UInt8) -> Self? {
            guard mask != 0 else { return nil }
            switch mask.trailingZeroBitCount {
            case 0: return .pricing
            case 1: return .security
            case 2: return .rollout
            case 3: return .integrations
            case 4: return .approval
            case 5: return .timing
            case 6: return .trials
            default: return .demo
            }
        }
    }

    @inline(__always)
    private static func containsQuote(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            for b in buf {
                if b >= 0x80 { return -1 }
                if b == 0x22 { return 1 }
            }
            return 0
        }
        if res >= 0 { return res == 1 }
        return text.contains(where: { "\"“”«»".contains($0) })
    }

    @inline(__always)
    private static func containsPivotForbidden(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            for b in buf {
                if b >= 0x80 { return -1 }
                if (b >= 48 && b <= 57) || b == 0x22 || b == 0x24 || b == 0x3F { return 1 }
            }
            return 0
        }
        if res >= 0 { return res == 1 }
        return text.contains(where: { $0.isNumber || "\"“”«»$€£?".contains($0) })
    }

    private static func matchesExclude(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            var i = 0
            while i < n {
                let b = base[i]
                if b == 0x3F || b == 0x21 || b == 0x2E || b == 0x3B { // ? ! . ;
                    if i &+ 2 < n && base[i &+ 1] == 0x20 { return 1 }
                    i &+= 1
                    continue
                }
                if !isRegexWord(b) {
                    i &+= 1
                    continue
                }
                let start = i
                i &+= 1
                while i < n && isRegexWord(base[i]) { i &+= 1 }
                let len = i &- start
                let p = base + start
                switch len {
                case 2:
                    if eqBytes(p, 2, "if") { return 1 }
                    if eqBytes(p, 2, "no") && (matchesSuffixWord(base, n, i, " longer") || matchesSuffixWord(base, n, i, " worries")) { return 1 }
                case 3:
                    if eqBytes(p, 3, "for") && matchesSuffixWord(base, n, i, " example") { return 1 }
                    if eqBytes(p, 3, "not") && matchesSuffixWord(base, n, i, " now") { return 1 }
                    if eqBytes(p, 3, "how") && matchesSuffixWord(base, n, i, " much time") { return 1 }
                    if eqBytes(p, 3, "all") && matchesSuffixWord(base, n, i, " set") { return 1 }
                case 4:
                    if eqBytes(p, 4, "said") || eqBytes(p, 4, "says") || eqBytes(p, 4, "asks") ||
                        eqBytes(p, 4, "told") || eqBytes(p, 4, "wait") || eqBytes(p, 4, "skip") { return 1 }
                    if eqBytes(p, 4, "hold") && matchesSuffixWord(base, n, i, " off") { return 1 }
                    if eqBytes(p, 4, "just") && matchesSuffixWord(base, n, i, " kidding") { return 1 }
                    if eqBytes(p, 4, "that") && matchesSuffixWord(base, n, i, "'s fine") { return 1 }
                case 5:
                    if eqBytes(p, 5, "asked") || eqBytes(p, 5, "later") { return 1 }
                    if eqBytes(p, 5, "never") && matchesSuffixWord(base, n, i, " mind") { return 1 }
                case 6:
                    if eqBytes(p, 6, "saying") { return 1 }
                case 7:
                    if eqBytes(p, 7, "imagine") || eqBytes(p, 7, "suppose") || eqBytes(p, 7, "claimed") ||
                        eqBytes(p, 7, "already") { return 1 }
                    if eqBytes(p, 7, "revisit") && matchesSuffixWord(base, n, i, " next") { return 1 }
                case 8:
                    if eqBytes(p, 8, "reported") || eqBytes(p, 8, "resolved") || eqBytes(p, 8, "answered") ||
                        eqBytes(p, 8, "postpone") { return 1 }
                case 9:
                    if eqBytes(p, 9, "mentioned") { return 1 }
                case 12:
                    if eqBytes(p, 12, "hypothetical") { return 1 }
                case 14:
                    if eqBytes(p, 14, "hypothetically") { return 1 }
                default: break
                }
            }
            return 0
        }
        if res >= 0 { return res == 1 }
        return exclude.matches(text)
    }

    private static func matchesPriceQuestion(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            var i = 0
            while i < n {
                if !isRegexWord(base[i]) { i &+= 1; continue }
                let start = i
                i &+= 1
                while i < n && isRegexWord(base[i]) { i &+= 1 }
                let len = i &- start
                let p = base + start
                switch len {
                case 3:
                    if eqBytes(p, 3, "fee") { return 1 }
                    if eqBytes(p, 3, "how") && matchesSuffixWord(base, n, i, " much") { return 1 }
                    if eqBytes(p, 3, "per") && (matchesSuffixWord(base, n, i, " seat") || matchesSuffixWord(base, n, i, " user")) { return 1 }
                case 4:
                    if eqBytes(p, 4, "cost") || eqBytes(p, 4, "fees") { return 1 }
                case 5:
                    if eqBytes(p, 5, "costs") || eqBytes(p, 5, "price") { return 1 }
                default: break
                }
            }
            return 0
        }
        if res >= 0 { return res == 1 }
        return priceQuestion.matches(text)
    }

    private static func matchesDirect(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            var sp1 = 0
            while sp1 < n && base[sp1] != 0x20 { sp1 &+= 1 }
            guard sp1 > 0 && sp1 < n else { return 0 }
            let okFirst: Bool
            switch sp1 {
            case 2: okFirst = eqBytes(base, 2, "do") || eqBytes(base, 2, "is")
            case 3: okFirst = eqBytes(base, 3, "how") || eqBytes(base, 3, "why") || eqBytes(base, 3, "who") ||
                eqBytes(base, 3, "can") || eqBytes(base, 3, "are")
            case 4: okFirst = eqBytes(base, 4, "what") || eqBytes(base, 4, "when") || eqBytes(base, 4, "will") ||
                eqBytes(base, 4, "does")
            case 5: okFirst = eqBytes(base, 5, "where") || eqBytes(base, 5, "which") || eqBytes(base, 5, "could") ||
                eqBytes(base, 5, "would")
            case 6: okFirst = eqBytes(base, 6, "what's")
            default: okFirst = false
            }
            guard okFirst else { return 0 }
            var sp2 = sp1 &+ 1
            while sp2 < n && base[sp2] != 0x20 { sp2 &+= 1 }
            guard sp2 > sp1 &+ 1 && sp2 < n else { return 0 }
            let restStart = sp2 &+ 1
            var restEnd = n
            if restEnd > restStart && base[restEnd &- 1] == 0x3F { restEnd &-= 1 }
            guard restEnd > restStart else { return 0 }
            for k in restStart..<restEnd {
                if base[k] == 0x3F { return 0 }
            }
            return 1
        }
        if res >= 0 { return res == 1 }
        return direct.matches(text)
    }

    private static func matchesDeferQuestion(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            var i = 0
            while i < n {
                if !isRegexWord(base[i]) { i &+= 1; continue }
                let start = i
                i &+= 1
                while i < n && isRegexWord(base[i]) { i &+= 1 }
                let len = i &- start
                let p = base + start
                switch len {
                case 4:
                    if eqBytes(p, 4, "drop") || eqBytes(p, 4, "park") || eqBytes(p, 4, "stop") { return 1 }
                    if eqBytes(p, 4, "move") && matchesSuffixWord(base, n, i, " on") { return 1 }
                    if eqBytes(p, 4, "next") && (matchesSuffixWord(base, n, i, " week") ||
                        matchesSuffixWord(base, n, i, " month") || matchesSuffixWord(base, n, i, " quarter") ||
                        matchesSuffixWord(base, n, i, " year")) { return 1 }
                case 5:
                    if eqBytes(p, 5, "defer") || eqBytes(p, 5, "pause") || eqBytes(p, 5, "table") { return 1 }
                case 6:
                    if eqBytes(p, 6, "change") && matchesSuffixWord(base, n, i, " the subject") { return 1 }
                default: break
                }
            }
            return 0
        }
        if res >= 0 { return res == 1 }
        return deferQuestion.matches(text)
    }

    private static func matchesOptOut(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            var i = 0
            while i < n {
                if !isRegexWord(base[i]) { i &+= 1; continue }
                let start = i
                i &+= 1
                while i < n && isRegexWord(base[i]) { i &+= 1 }
                let len = i &- start
                let p = base + start
                switch len {
                case 3:
                    if eqBytes(p, 3, "bye") { return 1 }
                    if eqBytes(p, 3, "not") && matchesSuffixWord(base, n, i, " now") { return 1 }
                    if eqBytes(p, 3, "sit") && (matchesSuffixWord(base, n, i, " out") || matchesSuffixWord(base, n, i, " this out")) { return 1 }
                case 4:
                    if eqBytes(p, 4, "pass") || eqBytes(p, 4, "drop") { return 1 }
                    if eqBytes(p, 4, "jump") && matchesSuffixWord(base, n, i, " off") { return 1 }
                    if eqBytes(p, 4, "just") && (matchesSuffixWord(base, n, i, " listen") || matchesSuffixWord(base, n, i, " listening")) { return 1 }
                    if eqBytes(p, 4, "stay") && matchesSuffixWord(base, n, i, " quiet") { return 1 }
                    if eqBytes(p, 4, "have") && matchesSuffixWord(base, n, i, " to go") { return 1 }
                    if eqBytes(p, 4, "need") && matchesSuffixWord(base, n, i, " to go") { return 1 }
                    if eqBytes(p, 4, "hold") && matchesSuffixWord(base, n, i, " off") { return 1 }
                    if eqBytes(p, 4, "step") && matchesSuffixWord(base, n, i, " away") { return 1 }
                case 5:
                    if eqBytes(p, 5, "leave") { return 1 }
                case 7:
                    if eqBytes(p, 7, "goodbye") { return 1 }
                    if eqBytes(p, 7, "signing") && matchesSuffixWord(base, n, i, " off") { return 1 }
                    if eqBytes(p, 7, "nothing") && (matchesSuffixWord(base, n, i, " to add") || matchesSuffixWord(base, n, i, " else to add")) { return 1 }
                default: break
                }
            }
            return 0
        }
        if res >= 0 { return res == 1 }
        return optOut.matches(text)
    }

    private static func matchesTransition(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress, n > 0 else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            switch base[0] {
            case 108: // 'l'
                return (matchesPrefixWord(base, n, "let's move on") ||
                        matchesPrefixWord(base, n, "let's move to") ||
                        matchesPrefixWord(base, n, "let's switch gears") ||
                        matchesPrefixWord(base, n, "let's switch topics") ||
                        matchesPrefixWord(base, n, "let's switch to") ||
                        matchesPrefixWord(base, n, "let's change the subject")) ? 1 : 0
            case 109: // 'm'
                return matchesPrefixWord(base, n, "moving on") ? 1 : 0
            case 110: // 'n'
                return (matchesPrefixWord(base, n, "next topic") ||
                        matchesPrefixWord(base, n, "next item") ||
                        matchesPrefixWord(base, n, "next slide")) ? 1 : 0
            case 111: // 'o'
                return matchesPrefixWord(base, n, "on another note") ? 1 : 0
            default:
                return 0
            }
        }
        if res >= 0 { return res == 1 }
        return transition.matches(text)
    }

    private static func matchesChangeSubject(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress, n > 0 else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            switch base[0] {
            case 108: // 'l'
                return (matchesPrefixWord(base, n, "let's look at") ||
                        matchesPrefixWord(base, n, "let's talk about") ||
                        matchesPrefixWord(base, n, "let's turn to")) ? 1 : 0
            case 98: // 'b'
                return matchesPrefixWord(base, n, "back to") ? 1 : 0
            default:
                return 0
            }
        }
        if res >= 0 { return res == 1 }
        return changeSubject.matches(text)
    }

    private static func matchesStillOpen(_ text: String) -> Bool {
        var copy = text
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            guard let base = buf.baseAddress else { return 0 }
            for i in 0..<n where base[i] >= 0x80 { return -1 }
            guard containsSubstr(base, n, " still ") else { return 0 }
            var i = 0
            while i < n {
                if !isRegexWord(base[i]) { i &+= 1; continue }
                let start = i
                i &+= 1
                while i < n && isRegexWord(base[i]) { i &+= 1 }
                let len = i &- start
                let p = base + start
                let verb = (len == 2 && eqBytes(p, 2, "is")) ||
                           (len == 3 && eqBytes(p, 3, "are")) ||
                           (len == 6 && eqBytes(p, 6, "remain")) ||
                           (len == 7 && eqBytes(p, 7, "remains"))
                if verb && (matchesSuffixWord(base, n, i, " still too high") ||
                            matchesSuffixWord(base, n, i, " still too expensive") ||
                            matchesSuffixWord(base, n, i, " still a concern") ||
                            matchesSuffixWord(base, n, i, " still a problem") ||
                            matchesSuffixWord(base, n, i, " still a blocker") ||
                            matchesSuffixWord(base, n, i, " still an issue")) {
                    return 1
                }
            }
            return 0
        }
        if res >= 0 { return res == 1 }
        return stillOpen.matches(text)
    }

    static func issue(_ turn: Turn, text: String) -> (topic: Topic, direct: Bool)? {
        // Fast zero-alloc topic bitmask check before running exclude check.
        let mask = Topic.matchesMask(text)
        guard var topic = Topic.first(in: mask) else { return nil }
        guard !containsQuote(text), !matchesExclude(text) else { return nil }
        // Setup fees and the cost of a trial are price questions. With
        // multiple independent subjects there is no safe single reminder.
        if mask.nonzeroBitCount > 1 {
            guard mask.nonzeroBitCount == 2, (mask & Topic.pricing.bit) != 0, matchesPriceQuestion(text),
                  !containsASCIISubstr(text, " and "), !containsASCIISubstr(text, " or ") else { return nil }
            topic = .pricing
        }
        if matchesDirect(text) {
            guard !matchesDeferQuestion(text) else { return nil }
            return (topic, true)
        }
        guard !containsASCIIByte(text, 0x3F) else { return nil }
        // Reuse the existing objection grammar. Bare mentions and requests
        // for a later conversation are not evidence of a recurring problem.
        let cue = SalesIntelligence.analyze([turn.line], sellers: [], buyers: [], through: turn.line.end).first
        guard cue?.kind == .pricing || cue?.kind == .blocker ||
                (cue == nil && matchesStillOpen(text)) else { return nil }
        return (topic, false)
    }

    /// Require a clear seller transition. Even a short reply, acknowledgement
    /// or possible answer is a reason to withhold the reminder.
    static func pivot(_ turn: Turn, awayFrom topic: Topic) -> Bool {
        let text = turn.text
        let subjects = Topic.matchesMask(text)
        return (matchesTransition(text) || (subjects != 0 && matchesChangeSubject(text))) &&
            !matchesExclude(text) && (subjects & topic.bit) == 0 &&
            !containsPivotForbidden(text)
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
    @inline(__always)
    static func isValidDisplayID(_ id: String) -> Bool {
        var copy = id
        let res: Int = copy.withUTF8 { buf in
            let n = buf.count
            for i in 0..<n where buf[i] >= 0x80 { return -1 }
            guard n <= 32 else { return 0 }
            for i in 0..<n {
                let b = buf[i]
                if !((b >= 97 && b <= 122) || b == 0x20 || b == 0x27 || b == 0x2D) { return 0 }
            }
            return 1
        }
        if res >= 0 { return res == 1 }
        return id.count <= 32 && id.allSatisfy({ $0.isLetter || " ’'-".contains($0) })
    }

    @inline(__always)
    static func containsLetterWord(_ text: String, word: Substring) -> Bool {
        var tCopy = text
        var wStr = String(word)
        let res: Int = tCopy.withUTF8 { tBuf in
            for b in tBuf where b >= 0x80 { return -1 }
            return wStr.withUTF8 { wBuf in
                for b in wBuf where b >= 0x80 { return -1 }
                let n = tBuf.count
                let m = wBuf.count
                guard m > 0, let tb = tBuf.baseAddress, let wb = wBuf.baseAddress else { return 0 }
                var i = 0
                while i < n {
                    while i < n && !(tb[i] >= 97 && tb[i] <= 122) { i &+= 1 }
                    if i == n { break }
                    let start = i
                    while i < n && (tb[i] >= 97 && tb[i] <= 122) { i &+= 1 }
                    if i &- start == m {
                        var eq = true
                        for k in 0..<m where tb[start &+ k] != wb[k] { eq = false; break }
                        if eq { return 1 }
                    }
                }
                return 0
            }
        }
        if res >= 0 { return res == 1 }
        return text.split(whereSeparator: { !$0.isLetter }).contains(word)
    }

    /// Compare changes of speaker, so splitting one utterance across captions
    /// cannot create a pattern of participation. Silence alone never qualifies.
    static func invitation(_ turns: [Turn], at time: Double) -> Self? {
        var exchanges = [Turn]()
        exchanges.reserveCapacity(turns.count)
        for turn in turns {
            if exchanges.last?.id == turn.id { exchanges.removeLast() }
            exchanges.append(turn)
        }
        guard exchanges.count >= 7, let latest = exchanges.last else { return nil }
        let recent = exchanges.suffix(4)
        guard recent.contains(where: \.seller), recent.contains(where: { !$0.seller }) else { return nil }
        var seen = Set<String>()
        seen.reserveCapacity(8)
        for r in recent { seen.insert(r.id) }
        var candidate: Turn?
        for i in exchanges.indices.dropLast(4).reversed() {
            let turn = exchanges[i]
            let gap = latest.line.end - turn.line.end
            if time - turn.line.end > 90 { break }
            guard !turn.seller, seen.insert(turn.id).inserted, gap >= 35,
                  exchanges[..<i].suffix(4).contains(where: { $0.id == turn.id && turn.line.end - $0.line.end <= 60 }),
                  turn.id != "buyer", turn.id != "seller",
                  isValidDisplayID(turn.id),
                  !matchesOptOut(turn.text) else { continue }
            guard candidate == nil else { return nil }
            candidate = turn
        }
        guard let candidate, let first = candidate.id.split(whereSeparator: { !$0.isLetter }).first else { return nil }
        // Suppress a repeated invitation or a captioned request to sit out.
        for turn in turns where turn.line.end > candidate.line.end - 60 {
            let needOpt = turn.id == candidate.id
            let needMention = turn.line.start >= candidate.line.end
            guard needOpt || needMention else { continue }
            let t = turn.text
            if needOpt && matchesOptOut(t) { return nil }
            if needMention && containsLetterWord(t, word: first) { return nil }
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
        firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }
}
