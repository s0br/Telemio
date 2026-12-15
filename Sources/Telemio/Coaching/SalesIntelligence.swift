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
        let trimmed = trimASCIIOrUnicode(speaker)
        guard !trimmed.isEmpty else { return nil }
        let key = trimmed.lowercased()
        switch key {
        case "", "speaker", "unknown", "unknown speaker", "unidentified", "observer", "unassigned": return nil
        default: return key
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    private static func trimASCIIOrUnicode(_ s: String) -> Substring {
        var hasNonASCII = false
        for b in s.utf8 where b >= 0x80 { hasNonASCII = true; break }
        if hasNonASCII {
            return Substring(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let utf8 = s.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end && isASCIIWhitespace(utf8[start]) { start = utf8.index(after: start) }
        while end > start {
            let prev = utf8.index(before: end)
            if isASCIIWhitespace(utf8[prev]) { end = prev } else { break }
        }
        return s[start..<end]
    }

    /// Single-pass normalizer equivalent to:
    /// `text.lowercased().replacingOccurrences(of: "’", with: "'").split(whereSeparator: \.isWhitespace).joined(separator: " ")`
    private static func normalize(_ text: String) -> String {
        var fastPath = true
        let utf8 = text.utf8
        for b in utf8 {
            if b >= 0x80 {
                fastPath = false
                break
            }
        }
        if !fastPath {
            return text.lowercased().replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count)
        var inSpace = true
        for b in utf8 {
            if isASCIIWhitespace(b) {
                if !inSpace {
                    out.append(0x20)
                    inSpace = true
                }
            } else {
                let low = (b >= 65 && b <= 90) ? (b &+ 32) : b
                out.append(low)
                inSpace = false
            }
        }
        if out.last == 0x20 { out.removeLast() }
        return String(decoding: out, as: UTF8.self)
    }

    private static func key(_ line: TranscriptLine) -> String {
        var hasher = SHA256()
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 72) { buf in
            let p = buf.baseAddress!
            var n = 0
            @inline(__always)
            func writeDecimal(_ value: UInt64) {
                var v = value
                var tmp = (UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                           UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                           UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                           UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))
                var len = 0
                withUnsafeMutableBytes(of: &tmp) { tRaw in
                    let t = tRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    repeat {
                        let q = v / 10
                        t[len] = UInt8(48 &+ (v &- q &* 10))
                        len &+= 1
                        v = q
                    } while v != 0
                    var k = len
                    while k > 0 {
                        k &-= 1
                        p[n] = t[k]
                        n &+= 1
                    }
                }
            }
            writeDecimal(line.start.bitPattern)
            p[n] = 0x7C; n &+= 1
            writeDecimal(line.end.bitPattern)
            p[n] = 0x7C; n &+= 1
            writeDecimal(UInt64(line.speaker.utf8.count))
            p[n] = 0x7C; n &+= 1
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: p, count: n))
        }
        var spk = line.speaker
        spk.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        var txt = line.text
        txt.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        let digest = hasher.finalize()
        return digest.withUnsafeBytes { raw in
            let src = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 44) { out in
                let dst = out.baseAddress!
                let alphabet: StaticString = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
                let tbl = alphabet.utf8Start
                var si = 0, di = 0
                while si < 30 {
                    let b0 = Int(src[si]), b1 = Int(src[si &+ 1]), b2 = Int(src[si &+ 2])
                    dst[di] = tbl[b0 >> 2]
                    dst[di &+ 1] = tbl[((b0 & 0x03) << 4) | (b1 >> 4)]
                    dst[di &+ 2] = tbl[((b1 & 0x0F) << 2) | (b2 >> 6)]
                    dst[di &+ 3] = tbl[b2 & 0x3F]
                    si &+= 3; di &+= 4
                }
                let b0 = Int(src[30]), b1 = Int(src[31])
                dst[40] = tbl[b0 >> 2]
                dst[41] = tbl[((b0 & 0x03) << 4) | (b1 >> 4)]
                dst[42] = tbl[(b1 & 0x0F) << 2]
                dst[43] = 0x3D // '='
                return String(decoding: out, as: UTF8.self)
            }
        }
    }

    /// Bounded per-line memoization cache for pure turn-intrinsic parsing/classification/hashing.
    /// Safe to share across sequential `CoachStream` updates because cached values depend only
    /// on the single `TranscriptLine` value (never on roles, exchange history, or time).
    final class LineCache: @unchecked Sendable {
        fileprivate struct Entry {
            let reported: Bool
            let subjectMask: UInt16
            let hasQuestionMark: Bool
            let hasDigit: Bool
            let closure: Bool
            let qualified: Bool
            let pivot: Bool
            let deferReply: Bool
            let directReference: Bool
            let money: Bool
            let wordCountAtLeast3: Bool
            let cue: (id: String, kind: Kind, question: String, reason: String)?
        }

        private let lock = NSLock()
        private var table: [TranscriptLine: Entry] = [:]
        private var order: [TranscriptLine] = []
        private let limit = 256

        func clear() {
            lock.lock()
            table.removeAll(keepingCapacity: true)
            order.removeAll(keepingCapacity: true)
            lock.unlock()
        }

        fileprivate func lookup(_ line: TranscriptLine) -> Entry? {
            lock.lock()
            let hit = table[line]
            lock.unlock()
            return hit
        }

        fileprivate func store(_ line: TranscriptLine, entry: Entry) {
            lock.lock()
            if table[line] == nil {
                if order.count >= limit {
                    let evicted = order.removeFirst()
                    table.removeValue(forKey: evicted)
                }
                order.append(line)
            }
            table[line] = entry
            lock.unlock()
        }
    }

    /// A completed turn can suggest a question without identifying a buyer.
    /// Only assigned roles in one unambiguous exchange can change follow-up state.
    static func analyze(_ lines: [TranscriptLine], sellers: Set<String>, buyers: Set<String>,
                        through time: Double) -> [Cue] {
        let team = Set(sellers.compactMap(speakerID)), clients = Set(buyers.compactMap(speakerID))
        var turns: [TranscriptLine] = []
        turns.reserveCapacity(lines.count)
        for line in lines {
            guard line.start.isFinite && line.start >= 0 && line.end.isFinite &&
                  line.end > line.start && line.end <= time &&
                  !trimASCIIOrUnicode(line.text).isEmpty else { continue }
            turns.append(line)
        }
        turns.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }

        var result = [Cue]()
        var previousEnd = -Double.infinity
        var exchange = Exchange()
        var speakerCache: [String: (seller: Bool, buyer: Bool, who: String?)] = [:]
        for (i, line) in turns.enumerated() {
            if (i & 31) == 0 && Task.isCancelled { return [] }
            let overlap = previousEnd > line.start || (i + 1 < turns.count && turns[i + 1].start < line.end)
            previousEnd = max(previousEnd, line.end)
            let roleInfo: (seller: Bool, buyer: Bool, who: String?)
            if let cached = speakerCache[line.speaker] {
                roleInfo = cached
            } else {
                let w = speakerID(line.speaker)
                let sel = w.map { team.contains($0) && !clients.contains($0) } ?? false
                let buy = w.map { clients.contains($0) && !team.contains($0) } ?? false
                let entry = (sel, buy, w)
                speakerCache[line.speaker] = entry
                roleInfo = entry
            }
            let who = roleInfo.who
            let seller = roleInfo.seller
            let buyer = roleInfo.buyer
            guard !overlap, line.text.utf8.count <= 4096 else {
                exchange = Exchange()
                continue
            }
            let s = normalize(line.text)
            let turnRef = TextRef(s)
            guard !reported(turnRef) else {
                exchange = Exchange()
                continue
            }
            exchange.expire(at: line.end)
            if seller {
                exchange.answer(turnRef, line: line, cues: &result)
                continue
            }
            if !buyer || who != exchange.buyer { exchange = Exchange() }
            if buyer { exchange.buyer = who }
            if !exchange.pending.isEmpty && !turnRef.hasQuestionMark && closure(turnRef) && !qualified(turnRef) {
                exchange.resolve(turnRef, line: line, cues: &result)
            }
            guard let (kind, reason) = classify(turnRef) else { continue }
            let cue = Cue(id: key(line), line: line, kind: kind, question: followUp(kind, turnRef),
                          reason: reason, status: .open, reply: nil)
            if buyer { exchange.add(cue, ref: turnRef, index: result.count) }
            result.append(cue)
        }
        return result
    }

    /// Incremental variant for `CoachStream` using `LineCache` to skip re-normalizing,
    /// re-classifying, and re-hashing unchanged turns in the rolling caption window.
    static func analyzeCached(_ lines: [TranscriptLine], sellers: Set<String>, buyers: Set<String>,
                              through time: Double, cache: LineCache) -> [Cue] {
        let team = Set(sellers.compactMap(speakerID)), clients = Set(buyers.compactMap(speakerID))
        var turns: [TranscriptLine] = []
        turns.reserveCapacity(lines.count)
        var alreadySorted = true
        var prevStart = -Double.infinity
        var prevEnd = -Double.infinity
        for line in lines {
            guard line.start.isFinite && line.start >= 0 && line.end.isFinite &&
                  line.end > line.start && line.end <= time &&
                  !trimASCIIOrUnicode(line.text).isEmpty else { continue }
            if line.start < prevStart || (line.start == prevStart && line.end < prevEnd) {
                alreadySorted = false
            }
            prevStart = line.start
            prevEnd = line.end
            turns.append(line)
        }
        if !alreadySorted {
            turns.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        }

        var result = [Cue]()
        var previousEnd = -Double.infinity
        var exchange = Exchange()
        var speakerCache: [String: (seller: Bool, buyer: Bool, who: String?)] = [:]
        for (i, line) in turns.enumerated() {
            if (i & 31) == 0 && Task.isCancelled { return [] }
            let overlap = previousEnd > line.start || (i + 1 < turns.count && turns[i + 1].start < line.end)
            previousEnd = max(previousEnd, line.end)
            let roleInfo: (seller: Bool, buyer: Bool, who: String?)
            if let cached = speakerCache[line.speaker] {
                roleInfo = cached
            } else {
                let w = speakerID(line.speaker)
                let sel = w.map { team.contains($0) && !clients.contains($0) } ?? false
                let buy = w.map { clients.contains($0) && !team.contains($0) } ?? false
                let entry = (sel, buy, w)
                speakerCache[line.speaker] = entry
                roleInfo = entry
            }
            let who = roleInfo.who
            let seller = roleInfo.seller
            let buyer = roleInfo.buyer
            guard !overlap, line.text.utf8.count <= 4096 else {
                exchange = Exchange()
                continue
            }
            let parsed: LineCache.Entry
            if let hit = cache.lookup(line) {
                parsed = hit
            } else {
                let s = normalize(line.text)
                let turnRef = TextRef(s)
                let isReported = reported(turnRef)
                let entry: LineCache.Entry
                if isReported {
                    entry = LineCache.Entry(reported: true, subjectMask: 0, hasQuestionMark: false,
                                            hasDigit: false, closure: false, qualified: false,
                                            pivot: false, deferReply: false, directReference: false,
                                            money: false, wordCountAtLeast3: false, cue: nil)
                } else {
                    let subj = Subject.matchMask(turnRef)
                    let classified = classify(turnRef)
                    let cueInfo: (id: String, kind: Kind, question: String, reason: String)?
                    if let (kind, reason) = classified {
                        cueInfo = (key(line), kind, followUp(kind, turnRef), reason)
                    } else {
                        cueInfo = nil
                    }
                    let isClos = !turnRef.hasQuestionMark && closure(turnRef)
                    entry = LineCache.Entry(
                        reported: false,
                        subjectMask: subj,
                        hasQuestionMark: turnRef.hasQuestionMark,
                        hasDigit: turnRef.hasDigit,
                        closure: isClos,
                        qualified: isClos ? qualified(turnRef) : false,
                        pivot: pivot(turnRef),
                        deferReply: deferReply(turnRef),
                        directReference: isClos ? directReference(turnRef) : false,
                        money: (classified?.0 == .clarification) ? money(turnRef) : false,
                        wordCountAtLeast3: wordCountAtLeast3(s),
                        cue: cueInfo
                    )
                }
                cache.store(line, entry: entry)
                parsed = entry
            }
            guard !parsed.reported else {
                exchange = Exchange()
                continue
            }
            exchange.expire(at: line.end)
            if seller {
                exchange.answerCached(parsed, line: line, cues: &result)
                continue
            }
            if !buyer || who != exchange.buyer { exchange = Exchange() }
            if buyer { exchange.buyer = who }
            if !exchange.pending.isEmpty && !parsed.hasQuestionMark && parsed.closure && !parsed.qualified {
                exchange.resolveCached(parsed, line: line, cues: &result)
            }
            guard let info = parsed.cue else { continue }
            let cue = Cue(id: info.id, line: line, kind: info.kind, question: info.question,
                          reason: info.reason, status: .open, reply: nil)
            if buyer { exchange.addCached(cue, entry: parsed, index: result.count) }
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
            let topics: UInt16
        }
        var buyer: String?
        var pending: [Pending] = []

        mutating func expire(at time: Double) {
            pending.removeAll { time - $0.end > 60 }
        }

        mutating func add(_ cue: Cue, ref: TextRef, index: Int) {
            if pending.count == 8 { pending.removeFirst() }
            // "How much does a trial cost?" still needs a price response.
            var topics = Subject.matchMask(ref)
            if cue.kind == .pricing || (cue.kind == .clarification && money(ref)) {
                topics = 1 << Subject.price.rawValue
            }
            pending.append(Pending(index: index, end: cue.line.end, topics: topics))
        }

        mutating func answer(_ ref: TextRef, line: TranscriptLine, cues: inout [Cue]) {
            guard !pending.isEmpty else { return }
            let s = ref.text
            let topics = Subject.matchMask(ref)
            let pivoted = pivot(ref)
            let relevant = pending.last { ($0.topics & topics) != 0 }
            let amount = (topics & (1 << Subject.price.rawValue)) != 0 && ref.hasDigit
            if let item = relevant, !pivoted, !deferReply(ref), amount || wordCountAtLeast3(s) {
                cues[item.index] = cues[item.index].updating(.addressed, reply: line)
            } else if let item = pending.last, pivoted, relevant == nil,
                      cues[item.index].status == .open, line.start - item.end <= 25 {
                cues[item.index] = cues[item.index].updating(.missed, reply: line)
            }
        }

        mutating func addCached(_ cue: Cue, entry: LineCache.Entry, index: Int) {
            if pending.count == 8 { pending.removeFirst() }
            var topics = entry.subjectMask
            if cue.kind == .pricing || (cue.kind == .clarification && entry.money) {
                topics = 1 << Subject.price.rawValue
            }
            pending.append(Pending(index: index, end: cue.line.end, topics: topics))
        }

        mutating func answerCached(_ entry: LineCache.Entry, line: TranscriptLine, cues: inout [Cue]) {
            guard !pending.isEmpty else { return }
            let topics = entry.subjectMask
            let pivoted = entry.pivot
            let relevant = pending.last { ($0.topics & topics) != 0 }
            let amount = (topics & (1 << Subject.price.rawValue)) != 0 && entry.hasDigit
            if let item = relevant, !pivoted, !entry.deferReply, amount || entry.wordCountAtLeast3 {
                cues[item.index] = cues[item.index].updating(.addressed, reply: line)
            } else if let item = pending.last, pivoted, relevant == nil,
                      cues[item.index].status == .open, line.start - item.end <= 25 {
                cues[item.index] = cues[item.index].updating(.missed, reply: line)
            }
        }

        mutating func resolveCached(_ entry: LineCache.Entry, line: TranscriptLine, cues: inout [Cue]) {
            let topics = entry.subjectMask
            var matchCount = 0
            var matched: Pending?
            for item in pending where topics == 0 || (item.topics & topics) != 0 {
                matchCount += 1
                matched = item
            }
            guard let item = matched, matchCount == 1 else { return }
            if topics == 0 {
                guard line.start - item.end <= 20, entry.directReference else { return }
            }
            cues[item.index] = cues[item.index].updating(.resolved, reply: line)
            pending.removeAll { $0.index == item.index }
        }

        mutating func resolve(_ ref: TextRef, line: TranscriptLine, cues: inout [Cue]) {
            let topics = Subject.matchMask(ref)
            let candidates = pending.filter { topics == 0 || ($0.topics & topics) != 0 }
            guard let item = candidates.last, candidates.count == 1 else { return }
            if topics == 0 {
                guard line.start - item.end <= 20, directReference(ref) else { return }
            }
            cues[item.index] = cues[item.index].updating(.resolved, reply: line)
            pending.removeAll { $0.index == item.index }
        }
    }

    private static func wordCountAtLeast3(_ s: String) -> Bool {
        var words = 0
        var inWord = false
        for b in s.utf8 {
            if b == 0x20 {
                inWord = false
            } else if !inWord {
                inWord = true
                words += 1
                if words >= 3 { return true }
            }
        }
        return false
    }

    private enum Subject: Int, Hashable {
        case price = 0, security, approval, rollout, evaluation, timing, comparison, value, need, next

        static let wordMap: [String: Subject] = {
            var m: [String: Subject] = [:]
            for w in ["price", "pricing", "cost", "costs", "afford", "fee", "fees", "quote", "budget",
                      "expensive", "discount", "cheaper", "costly", "funding", "dollars", "affordable"] { m[w] = .price }
            for w in ["security", "privacy", "compliance", "encryption", "sso", "audit", "hipaa", "soc"] { m[w] = .security }
            for w in ["approve", "approves", "approval", "approver", "signoff", "decide", "decides", "procurement",
                      "decision", "cfo", "board", "legal", "finance", "stakeholders"] { m[w] = .approval }
            for w in ["implement", "implementation", "rollout", "launch", "migrate", "migration", "integrate",
                      "integrations", "integration", "setup", "onboarding", "deploy", "deployment"] { m[w] = .rollout }
            for w in ["pilot", "trial", "evaluation", "demo", "proof", "poc"] { m[w] = .evaluation }
            for w in ["deadline", "date", "timeline", "timing", "quarter", "weeks", "months"] { m[w] = .timing }
            for w in ["comparison", "compare", "vendor", "competitor", "switching", "alternative"] { m[w] = .comparison }
            for w in ["roi", "mau", "dau", "adoption", "savings", "metric", "metrics", "payback", "measure", "success"] { m[w] = .value }
            for w in ["problem", "challenge", "priority", "goal", "workflow"] { m[w] = .need }
            for w in ["proposal", "invite", "meeting", "call", "schedule"] { m[w] = .next }
            return m
        }()

        static func matchMask(_ ref: TextRef) -> UInt16 {
            var mask: UInt16 = ref.subjectMask
            if ref.hasNonASCII {
                for token in ref.text.split(whereSeparator: { !$0.isLetter }) {
                    if let subj = wordMap[String(token)] { mask |= 1 << subj.rawValue }
                }
            }
            let priceBit: UInt16 = 1 << Subject.price.rawValue
            if (mask & priceBit) == 0 {
                if ref.hasCurrencyChar ||
                    SalesIntelligence.containsLiteral(ref, "per seat") ||
                    SalesIntelligence.containsLiteral(ref, "what range") ||
                    SalesIntelligence.containsLiteral(ref, "how much does") {
                    mask |= priceBit
                }
            }
            let approvalBit: UInt16 = 1 << Subject.approval.rawValue
            if (mask & approvalBit) == 0 {
                if SalesIntelligence.containsLiteral(ref, "sign off") ||
                    SalesIntelligence.containsLiteral(ref, "signs off") ||
                    SalesIntelligence.containsLiteral(ref, "sign-off") {
                    mask |= approvalBit
                }
            }
            let nextBit: UInt16 = 1 << Subject.next.rawValue
            if (mask & nextBit) == 0 {
                if SalesIntelligence.containsLiteral(ref, "next step") ||
                    SalesIntelligence.containsLiteral(ref, "follow up") {
                    mask |= nextBit
                }
            }
            return mask
        }
    }

    @inline(__always)
    private static func containsLiteral(_ ref: TextRef, _ needle: StaticString) -> Bool {
        if ref.hasNonASCII {
            return ref.text.contains(needle.withUTF8Buffer { String(decoding: $0, as: UTF8.self) })
        }
        var hay = ref.text
        return hay.withUTF8 { hBuf in
            let hLen = hBuf.count
            let nLen = needle.utf8CodeUnitCount
            guard nLen > 0, hLen >= nLen, let hBase = hBuf.baseAddress else { return nLen == 0 }
            let nBase = needle.utf8Start
            let first = nBase[0]
            let lastStart = hLen &- nLen
            var i = 0
            while i <= lastStart {
                if hBase[i] == first {
                    var j = 1
                    while j < nLen && hBase[i &+ j] == nBase[j] { j &+= 1 }
                    if j == nLen { return true }
                }
                i &+= 1
            }
            return false
        }
    }

    private static func makeMask(_ tokens: [String]) -> TokenMask {
        var m = TokenMask()
        for t in tokens {
            if let bit = tokenBits[t] { m.set(bit) }
        }
        return m
    }

    private static let butMask = makeMask(["but"])

    // Fixed 384-bit exact word-presence mask (no hash collisions across all trigger tokens).
    private struct TokenMask: Sendable {
        var w0: UInt64 = 0, w1: UInt64 = 0, w2: UInt64 = 0
        var w3: UInt64 = 0, w4: UInt64 = 0, w5: UInt64 = 0

        @inline(__always)
        mutating func set(_ bit: Int) {
            let shift = bit & 63
            switch bit >> 6 {
            case 0: w0 |= 1 &<< shift
            case 1: w1 |= 1 &<< shift
            case 2: w2 |= 1 &<< shift
            case 3: w3 |= 1 &<< shift
            case 4: w4 |= 1 &<< shift
            case 5: w5 |= 1 &<< shift
            default: break
            }
        }

        @inline(__always)
        func intersects(_ other: TokenMask) -> Bool {
            ((w0 & other.w0) | (w1 & other.w1) | (w2 & other.w2) |
             (w3 & other.w3) | (w4 & other.w4) | (w5 & other.w5)) != 0
        }
    }

    // Complete static table of ASCII [a-z0-9] trigger tokens across all compile-time patterns.
    private static let tokenBits: [String: Int] = {
        let all: [String] = [
            "hypothetical", "hypothetically", "suppose", "assuming", "pretend", "imagine", "example",
            "if", "say", "theory", "said", "says", "saying", "told", "reported", "claimed", "mentioned",
            "joking", "kidding", "sarcasm", "think", "unless", "whenever", "would",
            "that", "it", "this", "answer", "answers", "resolve", "resolves", "address", "addresses",
            "clear", "clears", "settle", "settles", "is",
            "issue", "concern", "problem", "blocker", "expensive", "high", "resolved", "addressed",
            "answered", "cleared", "budget", "afford",
            "but", "however", "maybe", "might", "pending", "subject", "still", "not", "within", "never",
            "covered", "discussed", "discuss", "cover", "talk",
            "move", "switch", "skip", "leave", "change", "moving", "next", "demo", "note", "news",
            "how", "what", "which", "who", "where", "when", "why", "does", "do", "are", "could",
            "can", "will", "may", "please",
            "longer", "isn", "aren", "wasn", "weren", "don", "didn", "doesn", "won", "no", "approved",
            "signed", "easy",
            "pricey", "costly", "price", "pricing", "cost", "costs", "quote", "fee", "fees", "funding",
            "affordable", "discount", "sticker", "budgeted",
            "worried", "concerned", "skeptical", "unsure", "concerns", "risk", "reservation",
            "reservations", "forward", "proceed", "sign", "buy", "dealbreaker", "breaker",
            "showstopper", "starter", "blocked", "blocking", "approval", "holding", "security",
            "infosec", "legal", "compliance", "soc", "soc2", "hipaa", "gdpr", "fedramp", "sso",
            "approve", "approves", "signs", "decision", "decide", "decides", "authorized", "able",
            "call", "manager", "boss", "cfo", "director", "procurement",
            "compared", "compare", "stack", "versus", "vs", "competing", "better", "different", "differ",
            "before", "yesterday", "last", "nothing", "spreadsheets", "manual", "expected", "average",
            "today", "target", "previous",
            "vendor", "supplier", "alternative", "competitor", "platform", "provider", "solution",
            "salesforce", "hubspot", "gong", "chorus", "clari", "outreach", "salesloft", "apollo",
            "zoominfo", "pipedrive", "zendesk", "intercom", "jira", "asana", "datadog", "snowflake",
            "tableau", "looker", "okta",
            "looking", "considering", "evaluating", "cheaper", "faster", "less", "switching", "instead",
            "replacing",
            "need", "want", "require", "request", "interested", "ready", "like", "let", "we", "i", "send",
            "pilot", "trial", "poc", "proof", "test", "sandbox", "evaluation",
            "priced", "prices", "quotes", "seat", "user", "much",
            "implement", "implementation", "deployment", "onboarding", "setup", "migration", "migrate",
            "integrate", "integration", "integrations", "rollout", "roll", "deploy", "training",
            "step", "steps", "proposal", "agreement", "invite", "contract", "meeting", "follow", "meet",
            "form", "calendar", "deck", "schedule", "reconnect", "redlines",
            "off", "wait", "postpone", "pause", "revisit", "defer", "back", "now", "priority", "later",
            "few", "until", "push", "yet", "table",
            "investment", "roi", "payback", "savings", "time", "hours", "spend", "revenue", "churn",
            "impact", "value", "costing", "save",
            "mau", "dau", "wau", "nps", "csat", "arr", "nrr", "kpi", "kpis", "users", "retention",
            "conversion", "activation", "win", "ramp", "adoption", "metric", "metrics", "success",
            "result", "results", "benefit", "benefits", "excitement",
            "measure", "track", "improve", "increase", "reduce", "boost", "drive", "goal", "benchmark",
            "measuring", "define", "criteria", "counts",
            "workflow", "challenge", "pain", "struggling", "solve", "manually", "long", "bottleneck",
            "cracks", "visibility", "slowing", "struggle",
            "renewal", "renews", "expires", "up", "live", "launch", "date", "deadline", "by", "sensitive",
            "place", "start", "timeline",
            "clarify", "mean", "explain", "include", "included", "walk", "work", "exceed", "exceeds",
            "fits", "finance"
        ]
        var dict: [String: Int] = [:]
        dict.reserveCapacity(all.count)
        var nextBit = 0
        for w in all where dict[w] == nil {
            precondition(nextBit < 384, "SalesIntelligence tokenBits exceeded 384-bit TokenMask capacity")
            dict[w] = nextBit
            nextBit += 1
        }
        return dict
    }()

    /// Zero-allocation open-addressed UTF-8 token lookup table mapping every ASCII
    /// trigger word and `Subject` keyword in a single pass with no `String` allocations.
    private final class WordTable: @unchecked Sendable {
        struct Entry {
            var hash: UInt64 = 0
            var offset: Int32 = 0
            var length: UInt16 = 0
            var tokenBit: Int16 = -1
            var subjectBit: UInt16 = 0
            var isQueryStart: Bool = false
        }

        private static let tableSize = 1024
        private static let tableMask = tableSize - 1
        private let entries: [Entry]
        private let pool: [UInt8]

        init() {
            let queryStarts: Set<String> = [
                "how", "what", "which", "who", "where", "when", "why", "does", "do",
                "is", "are", "could", "can", "will", "would", "may", "please"
            ]
            var combined: [String: (tokenBit: Int16, subjectBit: UInt16, query: Bool)] = [:]
            for (word, bit) in SalesIntelligence.tokenBits {
                combined[word] = (Int16(bit), 0, queryStarts.contains(word))
            }
            for (word, subj) in Subject.wordMap {
                var existing = combined[word] ?? (-1, 0, queryStarts.contains(word))
                existing.subjectBit |= 1 << subj.rawValue
                combined[word] = existing
            }

            var poolBytes: [UInt8] = []
            poolBytes.reserveCapacity(4096)
            var slots = [Entry](repeating: Entry(), count: Self.tableSize)

            for (word, info) in combined {
                let bytes = Array(word.utf8)
                let h = Self.fnv1a(bytes: bytes)
                var idx = Int(truncatingIfNeeded: h) & Self.tableMask
                while slots[idx].length != 0 {
                    idx = (idx + 1) & Self.tableMask
                }
                let off = Int32(poolBytes.count)
                poolBytes.append(contentsOf: bytes)
                slots[idx] = Entry(hash: h, offset: off, length: UInt16(bytes.count),
                                   tokenBit: info.tokenBit, subjectBit: info.subjectBit,
                                   isQueryStart: info.query)
            }
            self.entries = slots
            self.pool = poolBytes
        }

        @inline(__always)
        private static func fnv1a(bytes: [UInt8]) -> UInt64 {
            var h: UInt64 = 14695981039346656037
            for b in bytes { h ^= UInt64(b); h &*= 1099511628211 }
            return h == 0 ? 1 : h
        }

        @inline(__always)
        func lookup(_ ptr: UnsafePointer<UInt8>, length: Int, hash: UInt64) -> Entry? {
            var idx = Int(truncatingIfNeeded: hash) & Self.tableMask
            return entries.withUnsafeBufferPointer { eBuf in
                pool.withUnsafeBufferPointer { pBuf in
                    let eBase = eBuf.baseAddress!
                    let pBase = pBuf.baseAddress!
                    while true {
                        let e = eBase[idx]
                        if e.length == 0 { return nil }
                        if e.hash == hash && Int(e.length) == length {
                            if memcmp(pBase.advanced(by: Int(e.offset)), ptr, length) == 0 {
                                return e
                            }
                        }
                        idx = (idx &+ 1) & Self.tableMask
                    }
                }
            }
        }
    }

    private static let wordTable = WordTable()

    /// Pre-tokenized view of a normalized turn or clause; scans raw UTF-8 bytes once
    /// with zero heap allocations and lazily caches `NSRange` only if regex runs.
    private final class TextRef {
        let text: String
        let mask: TokenMask
        let subjectMask: UInt16
        let hasNonASCII: Bool
        let hasQuestionMark: Bool
        let hasQuoteChar: Bool
        let hasCurrencyChar: Bool
        let hasClauseDelimiter: Bool
        let hasDigit: Bool
        let startsWithQuery: Bool
        private var cachedRange: NSRange?

        init(_ text: String) {
            self.text = text
            var m = TokenMask()
            var sMask: UInt16 = 0
            var nonASCII = false
            var qMark = false
            var quote = false
            var currency = false
            var delimiter = false
            var digit = false
            var queryAtStart = false
            let table = SalesIntelligence.wordTable

            var copy = text
            copy.withUTF8 { buf in
                let count = buf.count
                guard let base = buf.baseAddress else { return }
                var i = 0
                while i < count {
                    let b = base[i]
                    if (b >= 97 && b <= 122) || (b >= 48 && b <= 57) {
                        let start = i
                        var h: UInt64 = 14695981039346656037
                        var allLetters = b >= 97
                        while i < count {
                            let c = base[i]
                            if c >= 97 && c <= 122 {
                                h ^= UInt64(c); h &*= 1099511628211
                                i &+= 1
                            } else if c >= 48 && c <= 57 {
                                allLetters = false
                                digit = true
                                h ^= UInt64(c); h &*= 1099511628211
                                i &+= 1
                            } else {
                                break
                            }
                        }
                        if h == 0 { h = 1 }
                        let len = i &- start
                        if let hit = table.lookup(base.advanced(by: start), length: len, hash: h) {
                            if hit.tokenBit >= 0 { m.set(Int(hit.tokenBit)) }
                            if allLetters { sMask |= hit.subjectBit }
                            if start == 0 && hit.isQueryStart { queryAtStart = true }
                        }
                        if !allLetters {
                            // Preserve letter-only subject tokenization (e.g. "soc" inside "soc2")
                            // independently of alphanumeric trigger-token lookup.
                            var j = start
                            while j < i {
                                while j < i && !(base[j] >= 97 && base[j] <= 122) { j &+= 1 }
                                let lStart = j
                                var lh: UInt64 = 14695981039346656037
                                while j < i && base[j] >= 97 && base[j] <= 122 {
                                    lh ^= UInt64(base[j]); lh &*= 1099511628211
                                    j &+= 1
                                }
                                let lLen = j &- lStart
                                if lLen > 0 {
                                    if lh == 0 { lh = 1 }
                                    if let subHit = table.lookup(base.advanced(by: lStart), length: lLen, hash: lh) {
                                        sMask |= subHit.subjectBit
                                    }
                                }
                            }
                        }
                    } else {
                        if b == 0x2E || b == 0x21 || b == 0x3B || b == 0x2C { delimiter = true }
                        else if b == 0x3F { qMark = true }
                        else if b == 0x22 { quote = true }
                        else if b == 0x24 { currency = true }
                        else if b >= 0x80 { nonASCII = true }
                        i &+= 1
                    }
                }
            }
            if nonASCII {
                if !quote { quote = text.contains(where: { "“”«»".contains($0) }) }
                if !currency { currency = text.contains(where: { "€£".contains($0) }) }
                if !digit { digit = text.contains(where: \.isNumber) }
            }
            self.mask = m
            self.subjectMask = sMask
            self.hasNonASCII = nonASCII
            self.hasQuestionMark = qMark
            self.hasQuoteChar = quote
            self.hasCurrencyChar = currency
            self.hasClauseDelimiter = delimiter
            self.hasDigit = digit
            self.startsWithQuery = queryAtStart
        }

        func range() -> NSRange {
            if let r = cachedRange { return r }
            let r = NSRange(text.startIndex..., in: text)
            cachedRange = r
            return r
        }
    }

    // Every pattern is fixed at compile time. Transcript strings are never
    // regex patterns or part of an identifier displayed outside this engine.
    private struct Pattern {
        let regex: NSRegularExpression
        let triggerMask: TokenMask
        let exactWordOnly: Bool

        init(triggers: [String], exactWordOnly: Bool = false, _ alternatives: String...) {
            regex = try! NSRegularExpression(pattern: #"\b(?:"# + alternatives.joined(separator: "|") + #")\b"#)
            var m = TokenMask()
            for t in triggers {
                if let bit = SalesIntelligence.tokenBits[t] {
                    m.set(bit)
                } else {
                    preconditionFailure("Unregistered SalesIntelligence trigger token: \(t)")
                }
            }
            self.triggerMask = m
            self.exactWordOnly = exactWordOnly
        }

        @inline(__always)
        func callAsFunction(_ ref: TextRef) -> Bool {
            if !ref.hasNonASCII {
                let hit = ref.mask.intersects(triggerMask)
                if exactWordOnly || !hit { return hit }
            }
            return regex.firstMatch(in: ref.text, range: ref.range()) != nil
        }
    }

    private static let reportedWords = Pattern(
        triggers: ["hypothetical", "hypothetically", "suppose", "assuming", "pretend", "imagine", "example",
                   "if", "say", "theory", "said", "says", "saying", "told", "reported", "claimed",
                   "mentioned", "joking", "kidding", "sarcasm", "think", "unless", "whenever", "would"],
        #"hypothetical(?:ly)?|suppose|assuming|pretend|imagine|for example|what if|let's say|in theory"#,
        #"said|says|saying|told|reported|claimed|mentioned|joking|kidding|sarcasm|the example|they think"#,
        #"^(?:if|unless|whenever|would it be|would that be) (?:it|this|that|the|we|i|too)"#)
    private static func reported(_ ref: TextRef) -> Bool {
        ref.hasQuoteChar || reportedWords(ref)
    }
    private static let directReference = Pattern(
        triggers: ["that", "it", "this"],
        #"^(?:that|it|this) (?:answers?|resolves?|addresses?|clears? up|settles?|is)"#)
    private static let closure = Pattern(
        triggers: ["answer", "answers", "resolve", "resolves", "address", "addresses", "clear", "clears",
                   "settle", "settles", "issue", "concern", "problem", "blocker", "expensive", "high",
                   "resolved", "addressed", "answered", "cleared", "within", "fits", "afford"],
        #"(?:that|this|it) (?:answers?|resolves?|addresses?|clears? up|settles?) (?:it|that|(?:the|our|my) (?:\w+ )?(?:question|concern|issue|objection|problem|blocker))"#,
        #"(?:no longer|isn't|is not|not) (?:a |an )?(?:issue|concern|problem|blocker|too expensive|too high)"#,
        #"(?:concern|issue|problem|blocker|question) (?:is |has been )(?:now )?(?:resolved|addressed|answered|cleared)"#,
        #"(?:within|fits) (?:the|our|my) budget|(?:we|i) can afford (?:that|it|this) now"#)
    private static let qualified = Pattern(
        triggers: ["unless", "if", "but", "however", "maybe", "might", "pending", "subject", "still",
                   "not", "within", "never"],
        #"unless|if|but|however|maybe|might|pending|subject to|still|not (?:yet|sure|resolved|answered|within)|isn't within|never"#)
    private static let deferReply = Pattern(
        triggers: ["covered", "discussed", "discuss", "cover", "answer", "talk"],
        #"haven't (?:covered|discussed)|(?:not|won't|can't|cannot) (?:discuss|cover|answer|talk about)"#,
        #"(?:discuss|cover|answer|talk about) .{1,36} (?:later|another time)"#)
    private static let pivot = Pattern(
        triggers: ["move", "switch", "skip", "leave", "change", "moving", "next", "demo", "note", "news"],
        #"let's (?:move (?:on|to)|switch (?:gears|topics)|skip|leave that|change the subject)"#,
        #"moving on|next (?:slide|topic|item)|back to (?:the|our) demo|on another note|in other news"#)

    private static func followUp(_ kind: Kind, _ ref: TextRef) -> String {
        switch kind {
        case .pricing where containsLiteral(ref, "budget") || containsLiteral(ref, "funding"):
            return "What range has been approved, and what should we include first?"
        case .clarification where (Subject.matchMask(ref) & (1 << Subject.price.rawValue)) != 0:
            return "Which quantities and fees should I break out in the quote?"
        case .blocker where (Subject.matchMask(ref) & (1 << Subject.security.rawValue)) != 0:
            return "What evidence would your security team need from us?"
        case .authority where containsLiteral(ref, "cfo") || containsLiteral(ref, "finance"):
            return "Which numbers will finance want to see before signing off?"
        case .evaluation where containsLiteral(ref, "demo"):
            return "What should we demonstrate using an example from your team?"
        case .value where containsLiteral(ref, "measuring") || containsLiteral(ref, "success criteria"):
            return "Which result would count as success, and how would you check it?"
        case .value where containsLiteral(ref, "adoption") || containsLiteral(ref, "mau") || containsLiteral(ref, "active users"):
            return "What would count as regular use for your team?"
        case .implementation where containsLiteral(ref, "integrat"):
            return "Which system should the integration connect to first?"
        default: return kind.question
        }
    }

    private static let query = Pattern(
        triggers: ["how", "what", "which", "who", "where", "when", "why", "does", "do", "is", "are",
                   "could", "can", "will", "would", "may", "please"],
        #"^(?:how|what|what's|which|who|where|when|why|does|do|is|are|could|can|will|would|may|please)"#)
    private static let negated = Pattern(
        triggers: ["longer", "not", "isn", "aren", "wasn", "weren", "don", "didn", "doesn", "never",
                   "won", "no", "expensive", "within", "approved", "signed", "easy"],
        #"no longer|not (?:too|an? (?:problem|concern|issue|blocker)|concerned|worried|interested|looking|asking|requesting|considering|planning|evaluating|comparing|going to)"#,
        #"(?:isn't|aren't|wasn't|weren't|don't|do not|didn't|doesn't|never|won't) (?:really )?(?:an?|too|want|need|require|plan|have (?:an? )?(?:problem|concern))"#,
        #"no (?:issues?|problems?|concerns?|blockers?|budget constraints?|need for)|would be too expensive"#,
        #"don't have blockers|don't have any blockers|no budget issues|don't worry about"#,
        #"won't be an issue|won't be a problem|not expensive"#,
        #"within budget|budget is approved|already approved"#,
        #"already signed off|no approval needed|no sign off needed|easy to implement"#,
        #"no migration needed"#)
    private static let priceIssue = Pattern(
        triggers: ["pricey", "costly", "afford", "budget", "exceed", "exceeds", "price", "pricing",
                   "cost", "costs", "quote", "fee", "fees", "funding", "expensive", "affordable",
                   "discount", "sticker", "budgeted"],
        #"too (?:pricey|costly)|(?:couldn't|can not) afford|(?:over|outside|beyond|above|exceeds?) (?:our |my |the )?budget"#,
        #"(?:price|pricing|cost|quote|fee|fees) (?:is|are|seems?|looks?) (?:a (?:problem|concern|blocker)|(?:too |really |very )?high)"#,
        #"(?:budget|funding) (?:is |was |has been )?(?:tight|frozen|cut|limited|blocked)|(?:we|i) (?:have no|don't have|do not have) (?:any |a |the )?(?:budget|funding)"#,
        #"too expensive|can't afford|cannot afford|pricing is too high|costs too much|more than we can afford"#,
        #"(?:doesn't|does not|won't) fit (?:in )?(?:our|my|the) budget|(?:isn't|is not) affordable"#,
        #"(?:concerned|worried) about (?:the |your )?(?:price|pricing|costs?|fees?)"#,
        #"hard to justify the cost|need a discount|sticker shock|more than we budgeted|out of budget"#)
    private static let obstacle = Pattern(
        triggers: ["worried", "concerned", "skeptical", "unsure", "concern", "concerns", "problem",
                   "issue", "risk", "reservation", "reservations", "forward", "proceed", "sign",
                   "buy", "switch", "dealbreaker", "breaker", "showstopper", "starter", "blocker",
                   "blocked", "blocking", "approval", "holding", "security", "infosec", "legal",
                   "compliance", "soc", "soc2", "hipaa", "gdpr", "fedramp", "sso"],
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
        triggers: ["approval", "approve", "approves", "sign", "signs", "decision", "decide", "decides",
                   "authorized", "able", "buy", "call", "manager", "boss", "cfo", "director",
                   "procurement", "budget"],
        #"(?:need|needs|require|requires|must|have to|has to|waiting for) (?:our |the |a |an )?(?:\w+ )?(?:approval|approve|sign[- ]off|decision)"#,
        #"(?:who|cfo|procurement|finance|legal|board) (?:else )?(?:has to |must |needs to |can |will )?(?:decides?|approves?|signs? off|makes? the decision)"#,
        #"decision.maker|(?:i|we)(?:'m| am| are|'re) not (?:authorized|able) to (?:sign|approve)"#,
        #"loop in .{1,28}sign[- ]off|(?:need|needs) to sign[- ]off|get buy.in|need approval|needs approval|not my call|board approval"#,
        #"(?:need|require|waiting for) (?:our |the |my )?\w+ to (?:approve|sign[- ]off|decide)"#,
        #"(?:get|secure|require) (?:a |the )?sign[- ]off|(?:check|speak) with (?:my|our) (?:manager|boss|cfo|director)"#,
        #"involve procurement|through procurement|owns the budget|controls the budget"#,
        #"makes the call|talk to my boss|ask my boss"#)
    private static let comparison = Pattern(
        triggers: ["compared", "compare", "stack", "versus", "vs", "moving", "competing", "better",
                   "different", "differ"],
        #"compared to|compare to|compare with|compare against|stack up against|versus|vs|moving off"#,
        #"competing with"#,
        #"better than|different from|differ from"#)
    private static let nonCompetitor = Pattern(
        triggers: ["before", "yesterday", "last", "nothing", "spreadsheets", "manual", "expected",
                   "average", "today", "target", "previous"],
        #"than before|than yesterday|than last|than nothing|than spreadsheets|than manual|than expected|than average"#,
        #"from before|from yesterday|from last|replacing manual|replacing spreadsheets"#,
        #"(?:to|with|against|versus|vs) (?:before|last|yesterday|today|our target|the previous)"#)
    private static let alternatives = Pattern(
        triggers: ["vendor", "supplier", "alternative", "competitor", "platform", "provider", "solution"],
        #"(?:switch(?:ing)? from|replacing|also (?:looking at|considering|evaluating)) (?:our|another|the (?:other|current)|\w+ and) (?:\w+ )?(?:vendor|supplier|alternative|competitor|platform)"#,
        #"(?:our|the) (?:other|current|existing) (?:provider|vendor|solution) (?:is|costs?|offers?|includes?)"#)
    private static let competitors = Pattern(
        triggers: ["salesforce", "hubspot", "gong", "chorus", "clari", "outreach", "salesloft", "apollo",
                   "zoominfo", "pipedrive", "zendesk", "intercom", "jira", "asana", "datadog",
                   "snowflake", "tableau", "looker", "okta"],
        exactWordOnly: true,
        #"salesforce|hubspot|gong|chorus|clari|outreach|salesloft|apollo|zoominfo|pipedrive|zendesk"#,
        #"intercom|jira|asana|datadog|snowflake|tableau|looker|okta"#)
    private static let comparisonContext = Pattern(
        triggers: ["looking", "considering", "evaluating", "cheaper", "faster", "less", "switch",
                   "switching", "instead", "replacing"],
        #"also (?:looking at|considering|evaluating)|cheaper|faster|costs less|switch(?:ing)? from|instead of|replacing"#)
    private static let requested = Pattern(
        triggers: ["need", "want", "require", "request", "interested", "looking", "ready", "would",
                   "like", "let", "we", "i", "send", "please"],
        #"need|want|require|request|interested in|looking for|ready to|would like|like to|let's|we'll|i'll|send|please"#)
    private static let trial = Pattern(
        triggers: ["pilot", "trial", "demo", "poc", "proof", "test", "sandbox", "evaluation"],
        #"pilot|trial|demo|poc|proof.of.concept|test drive|sandbox access|test environment|evaluation period"#)
    private static let money = Pattern(
        triggers: ["pricing", "priced", "price", "prices", "cost", "costs", "quote", "quotes", "fee",
                   "fees", "budget", "discount", "seat", "user", "much"],
        #"pricing|priced|prices?|costs?|quotes?|fees?|budget|discount|per seat|per user|how much (?:does|is|do|are|would|for) (?:it|this|that|you|your|a|the)"#)
    private static let setup = Pattern(
        triggers: ["implement", "implementation", "deployment", "onboarding", "setup", "migration",
                   "migrate", "integrate", "integration", "integrations", "rollout", "roll", "deploy",
                   "training"],
        #"implement|implementation|deployment|onboarding|setup|migration|migrate|integrat(?:e|ion|ions)|rollout|roll out|deploy|training our team"#)
    private static let nextAction = Pattern(
        triggers: ["step", "steps", "proposal", "agreement", "invite", "contract", "meeting", "call",
                   "follow", "meet", "form", "calendar", "deck", "schedule", "reconnect", "redlines"],
        #"next steps?|send (?:us |me )?(?:a |the )?(?:proposal|agreement|invite|contract)"#,
        #"(?:schedule|book|set up) (?:a |another |our |the )?(?:meeting|call|follow.up)|can we meet|let's meet"#,
        #"send a proposal|send the proposal|send an order form|on the calendar|share the deck"#,
        #"let's schedule|let's reconnect|review redlines"#)
    private static let delay = Pattern(
        triggers: ["off", "wait", "postpone", "pause", "revisit", "defer", "back", "now", "priority",
                   "later", "next", "few", "until", "push", "yet", "table"],
        #"(?:let's|we should|can we|we need to|we have to) (?:hold off|wait|postpone|pause|revisit|defer|push (?:this|it) back)"#,
        #"not right now|not a priority|pause on this|revisit this later|revisit in|revisit next"#,
        #"circle back next|reach back out in|touch base next|follow up next quarter"#,
        #"follow up next year|follow up in a few|wait until|push this to|push it to"#,
        #"too busy right now|no bandwidth right now|maybe later|not ready yet|table this"#,
        #"not until next"#)
    private static let valueDirect = Pattern(
        triggers: ["investment", "roi", "payback", "savings", "time", "hours", "spend", "revenue",
                   "churn", "costs", "impact", "value", "costing", "save"],
        #"return on investment|measure roi|prove roi|show roi|payback period|cost savings"#,
        #"save us time|saves us time|save hours|justify the spend|impact on revenue"#,
        #"increase revenue|reduce churn|cut costs|measurable impact|quantify the value"#,
        #"costing us|hours (?:per|a) (?:day|week|month)|how much time (?:would|could|can|will|do) we save"#)
    private static let measures = Pattern(
        triggers: ["mau", "dau", "wau", "nps", "csat", "arr", "nrr", "kpi", "kpis", "users",
                   "retention", "conversion", "activation", "win", "ramp", "adoption", "metric",
                   "metrics", "success", "result", "results", "benefit", "benefits", "impact",
                   "excitement", "roi", "payback"],
        #"mau|dau|wau|nps|csat|arr|nrr|kpi|kpis|active users|retention rate|conversion rate"#,
        #"activation rate|win rate|ramp time"#,
        #"adoption|metrics?|success|results?|benefits?|impact|excitement|roi|payback"#)
    private static let metricContext = Pattern(
        triggers: ["measure", "track", "improve", "increase", "reduce", "boost", "target", "drive",
                   "goal", "benchmark", "measuring", "metric", "define", "criteria", "counts"],
        #"measure|track|improve|increase|reduce|boost|target|drive|goal|benchmark"#,
        #"measuring|as a metric|define|success criteria|what counts as"#)
    private static let pain = Pattern(
        triggers: ["workflow", "challenge", "pain", "struggling", "time", "solve", "improve", "goal",
                   "manually", "hours", "long", "bottleneck", "cracks", "visibility", "slowing",
                   "problem", "priority", "struggle"],
        #"current workflow|our workflow is|biggest challenge|biggest pain|struggling with"#,
        #"hard time with|trying to solve|looking to improve|our goal is|doing it manually"#,
        #"track it manually|track everything manually|takes us hours|takes too long"#,
        #"major bottleneck|falling through the cracks|no visibility into"#,
        #"slowing us down|(?:our|my) (?:problem|challenge|priority|pain point) is|struggle with"#)
    private static let when = Pattern(
        triggers: ["renewal", "renews", "expires", "up", "live", "launch", "date", "deadline", "by",
                   "sensitive", "place", "start", "timeline"],
        #"up for renewal|renewal is|contract renews|contract expires|contract is up|go live by"#,
        #"go live in|go live before|live before|launch by|target date|hard deadline|our deadline"#,
        #"deadline is|need this by|need it by|need it live|time sensitive|in place by"#,
        #"when can we start|timeline is"#)
    private static let explanation = Pattern(
        triggers: ["clarify", "mean", "explain", "include", "included", "walk", "work"],
        #"can you clarify|could you clarify|what do you mean by|can you explain|could you explain"#,
        #"does that include|is that included|walk me through|how does that work"#,
        #"what(?: is|'s) included"#)

    private static func isComparison(_ c: TextRef) -> Bool {
        if nonCompetitor(c) { return false }
        return comparison(c) || alternatives(c) || (competitors(c) && comparisonContext(c))
    }

    private static func isValue(_ c: TextRef) -> Bool {
        valueDirect(c) || (measures(c) && metricContext(c))
    }

    private static func splitClauses(_ s: String) -> [String] {
        var result: [String] = []
        let utf8 = s.utf8
        var segStart = utf8.startIndex
        let end = utf8.endIndex
        var idx = segStart

        func emitSegment(_ a: String.Index, _ b: String.Index) {
            var cur = a
            while cur < b {
                // Split on " but "
                if let range = s[cur..<b].range(of: " but ") {
                    let piece = trimASCIIOrUnicode(String(s[cur..<range.lowerBound]))
                    if !piece.isEmpty { result.append(String(piece)) }
                    cur = range.upperBound
                } else {
                    let piece = trimASCIIOrUnicode(String(s[cur..<b]))
                    if !piece.isEmpty { result.append(String(piece)) }
                    break
                }
            }
        }

        while idx < end {
            let b = utf8[idx]
            if b == 0x2E || b == 0x21 || b == 0x3B || b == 0x2C { // . ! ; ,
                if segStart < idx { emitSegment(segStart, idx) }
                idx = utf8.index(after: idx)
                segStart = idx
            } else {
                idx = utf8.index(after: idx)
            }
        }
        if segStart < end { emitSegment(segStart, end) }
        return result
    }

    private static func classify(_ turnRef: TextRef) -> (Kind, String)? {
        let s = turnRef.text
        // Fast path: single clause with no punctuation delimiters or " but " reuses `turnRef` directly!
        let mayHaveBut = turnRef.hasNonASCII || turnRef.mask.intersects(butMask)
        let clauseRefs: [TextRef]
        if !turnRef.hasClauseDelimiter && (!mayHaveBut || !containsLiteral(turnRef, " but ")) {
            let trimmed = trimASCIIOrUnicode(s)
            if trimmed.isEmpty { return nil }
            clauseRefs = trimmed.count == s.count ? [turnRef] : [TextRef(String(trimmed))]
        } else {
            let parts = splitClauses(s)
            guard !parts.isEmpty else { return nil }
            clauseRefs = parts.map(TextRef.init)
        }
        var fallback: (Kind, String)?
        for c in clauseRefs {
            if negated(c) || closure(c) { continue }
            let question = c.hasQuestionMark || (c.hasNonASCII ? query(c) : c.startsWithQuery)
            if !question && priceIssue(c) { return (.pricing, "Price or budget barrier expressed") }
            if !question && obstacle(c) { return (.blocker, "A specific obstacle or concern was raised") }
            if delay(c) { return (.deferral, "Timeline deferred or deprioritized") }
            guard fallback == nil else { continue }
            if isComparison(c) { fallback = (.comparison, "Competitor or alternative comparison raised") }
            else if decision(c) { fallback = (.authority, "Stakeholder or approval authority referenced") }
            else if isValue(c) { fallback = (.value, "An outcome or a way to measure it came up") }
            else {
                let ask = question || requested(c)
                if ask && money(c) && !containsLiteral(c, "how much time") { fallback = (.clarification, "Pricing or commercial clarification requested") }
                else if ask && trial(c) { fallback = (.evaluation, "Trial, demo or evaluation requested") }
                else if ask && nextAction(c) { fallback = (.nextStep, "Concrete next step or follow-up proposed") }
                else if ask && setup(c) { fallback = (.implementation, "Setup, integration or rollout discussed") }
                else if when(c) { fallback = (.timing, "Timeline or renewal date mentioned") }
                else if explanation(c) { fallback = (.clarification, "Product or scope clarification requested") }
                else if pain(c) { fallback = (.discovery, "Current workflow, pain point or goal shared") }
            }
        }
        return fallback
    }
}
