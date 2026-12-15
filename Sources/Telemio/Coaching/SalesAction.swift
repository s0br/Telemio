import Foundation

/// A deliberately narrow English grammar. Bind the owner, action object and
/// deadline in the same clause. Never borrow a stray date from another clause.
struct SalesAction {
    enum Actor { case speaker, buyer, joint, team }
    let label: String
    let actor: Actor
    let deadline: String
    let proposal: Bool

    var pilot: Bool {
        ["pilot", "trial", "proof of concept", "poc", "kickoff"].contains { label.lowercased().contains($0) }
    }

    func candidate(from line: TranscriptLine, seller: Bool) -> SalesCommitment {
        let owner: String
        switch actor {
        case .speaker: owner = line.speaker
        case .buyer: owner = ""
        case .joint: owner = "Both sides"
        case .team: owner = seller ? "Seller team" : "Buyer team"
        }
        let proposed = seller || proposal
        return SalesCommitment(stage: proposed ? .proposed : .accepted, action: label,
                               owner: owner, deadline: deadline, evidence: [SalesAnchor(line)])
    }

    private static let day =
        #"(?:today|tomorrow|(?:(?:this|next) )?(?:mon(?:day)?|tue(?:s|sday)?|wed(?:nesday)?|thu(?:rs|rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?|week)|(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?) (?:[12]\d|3[01]|0?[1-9])(?:st|nd|rd|th)?(?:,? 20\d\d)?|20\d\d-\d\d-\d\d|\d{1,2}[/-]\d{1,2}(?:[/-]\d{2,4})?|the \d{1,2}(?:st|nd|rd|th))"#
        + #"(?: (?:morning|afternoon|evening))?(?:,? (?:(?:at |by )?(?:2[0-3]|[01]?\d)(?::[0-5]\d)?|(?:at|by) (?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|noon|midnight))(?: ?(?:[ap]m|[ap]\.m\.?))?(?: (?:[epcm][ds]?t|utc|gmt))?)?"#
    private static let prefix = #"(?:on |by |before |for )?"#
    private static let expression: NSRegularExpression = {
        let subject = #"(i'll|we'll|i will|we will|i am going to|we are going to|let's|can we|could we|shall we|what if we|would you|will you|can you|could you|should i|shall i|can i|could i|how about we)"#
        let verb = #"(follow up|check with|set up|send|share|schedule|book|organize|arrange|review|submit|invite|meet|call|email|sign|start|run|deliver|confirm|approve|prepare|introduce|connect|present|circulate|provide|forward|reconnect|talk|sync|discuss|finalize|join|launch|sign off on)"#
        // Unknown objects fail closed, even if they follow a familiar verb.
        let object = #"(?: (?:you |us |me )?(?:(?:a|an|the|our|your|my|this|that|some) )?(?:(?:updated|draft|revised|signed|formal|final|pricing|calendar|project|demo|trial|pilot|sales|kickoff|follow.up) )?(pilot kickoff|pilot|kickoff|trial|proof of concept|poc|invite|invitation|proposal|pricing|quote|estimate|contract|agreement|nda|paperwork|details|materials|documents|docs|numbers|deck|presentation|scope|requirements|data|budget|call|meeting|demo|team|procurement|legal|finance|schedule|plan|feedback|order|purchase order|invoice|timeline|next steps|it|that|this|you|us|them|up))?"#
        let recipient = #"(?: (?:over|with (?:you|us|the team)|to (?:you|us|the team)))?"#
        let end = #"(?=[.,!?;]|$| (?:when|once|after|as soon as|because|while|and|but|to discuss|to review|to go over)\b)"#
        let pattern = #"^(?:(?:yes|sure|sounds good|great|okay|ok|actually|agreed|perfect|then|that works|fine)[,.!]? )?"#
            + subject + " " + verb + object + recipient + "(?: " + prefix + "(" + day + "))?" + end
        return try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }()
    private static let dateReply = try! NSRegularExpression(
        pattern: #"^(?:yes,? |let's do |how about |what about |could we do |can we do )?"# + prefix + "(" + day + #")(?: works(?: for (?:us|me))?| instead)?[.!?]?$"#,
        options: .caseInsensitive)
    private static let correction = try! NSRegularExpression(
        pattern: #"^(?:(?:actually|sorry|correction),? )?make that "# + prefix + "(" + day + #")(?: instead)?[.!]?$"#,
        options: .caseInsensitive)
    private static let clockCorrection = try! NSRegularExpression(
        pattern: #"^(?:(?:actually|sorry|correction),? )?make that (?:at )?((?:2[0-3]|[01]?\d)(?::[0-5]\d)?(?: ?(?:[ap]m|[ap]\.m\.?))?(?: (?:[epcm][ds]?t|utc|gmt))?)(?: instead)?[.!]?$"#,
        options: .caseInsensitive)
    private static let timedDay = try! NSRegularExpression(
        pattern: #"^(.+?) (at|by) (?:\d{1,2}(?::[0-5]\d)?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|noon|midnight)(?: ?(?:[ap]m|[ap]\.m\.?))?(?: (?:[epcm][ds]?t|utc|gmt))?$"#,
        options: .caseInsensitive)
    private static let retraction = try! NSRegularExpression(
        pattern: #"^(?:actually,? )?(i|we) (?:can't|cannot|won't|will not|can no longer) (.+)$"#,
        options: .caseInsensitive)
    private static let available = try! NSRegularExpression(
        pattern: #"^(?:does|would|will) ("# + day + #") (?:work|be (?:good|okay|ok))(?: for (?:you|us|a meeting|a call|a demo))?[?.!]?$"#,
        options: .caseInsensitive)

    private static let expressionFirstWords: Set<String> = [
        "yes", "sure", "sounds", "great", "okay", "ok", "actually", "agreed", "perfect",
        "then", "that", "fine", "i'll", "we'll", "i", "we", "let's", "can", "could",
        "shall", "what", "would", "will", "should", "how"
    ]

    /// Normalize smart apostrophe and collapse whitespace in one fast pass (preserving case for deadlines).
    static func cleanWhitespace(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        if input.utf8.allSatisfy({ $0 < 0x80 }) {
            // Fast pure-ASCII check: if already clean (no leading/trailing/double/non-space whitespace), return directly.
            let bytes = input.utf8
            var clean = true
            var prevSpace = true
            for b in bytes {
                if b == 0x20 {
                    if prevSpace { clean = false; break }
                    prevSpace = true
                } else if b >= 0x09 && b <= 0x0D {
                    clean = false; break
                } else {
                    prevSpace = false
                }
            }
            if clean && !prevSpace { return input }
            var out: [UInt8] = []
            out.reserveCapacity(bytes.count)
            var inSpace = true
            for b in bytes {
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    if !inSpace { out.append(0x20); inSpace = true }
                } else {
                    out.append(b); inSpace = false
                }
            }
            if out.last == 0x20 { out.removeLast() }
            return String(decoding: out, as: UTF8.self)
        }
        return input.replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    @inline(__always)
    private static func firstWordLowerASCII(_ clean: String) -> String? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(12)
        for b in clean.utf8 {
            if b == 0x20 || b == 0x2C || b == 0x2E || b == 0x21 { break } // space , . !
            if b >= 0x80 { return nil }
            bytes.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
            if bytes.count > 12 { return nil }
        }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    @inline(__always)
    private static func containsLowerASCII(_ s: String, needle: StaticString) -> Bool {
        let nCount = needle.utf8CodeUnitCount
        let hCount = s.utf8.count
        guard hCount >= nCount else { return false }
        let nPtr = needle.utf8Start
        return s.utf8.withContiguousStorageIfAvailable { hBuf -> Bool in
            let first = nPtr[0]
            let limit = hCount - nCount
            var i = 0
            while i <= limit {
                var b = hBuf[i]
                if b >= 65 && b <= 90 { b &+= 32 }
                if b == first {
                    var j = 1
                    while j < nCount {
                        var c = hBuf[i &+ j]
                        if c >= 65 && c <= 90 { c &+= 32 }
                        if c != nPtr[j] { break }
                        j &+= 1
                    }
                    if j == nCount { return true }
                }
                i &+= 1
            }
            return false
        } ?? s.lowercased().contains(needle.description)
    }

    private static func groupsClean(_ expression: NSRegularExpression, in clean: String) -> [String]? {
        guard clean.utf8.count <= 2048 else { return nil }
        let ns = clean as NSString
        guard let match = expression.firstMatch(in: clean, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var out: [String] = []
        out.reserveCapacity(match.numberOfRanges)
        for i in 0..<match.numberOfRanges {
            let r = match.range(at: i)
            out.append(r.location != NSNotFound ? ns.substring(with: r) : "")
        }
        return out
    }

    private static func groups(_ expression: NSRegularExpression, in input: String) -> [String]? {
        guard input.utf8.count <= 2048 else { return nil }
        return groupsClean(expression, in: cleanWhitespace(input))
    }

    /// A single caption can contain multiple complete promises. Split only
    /// declarative first-person actions. Never carry an owner across speakers
    /// or reuse a date from a neighboring clause.
    private static let conjunction = try! NSRegularExpression(
        pattern: #"[.!;]\s+(?=(?:i|we)(?:'ll| will) )|(?:,\s*|\s+)and\s+(?:then\s+)?"#,
        options: .caseInsensitive)

    static func concurrentPromises(_ input: String) -> [SalesAction] {
        guard input.utf8.count <= 2048, !input.contains("?") else { return [] }
        return concurrentPromisesClean(cleanWhitespace(input))
    }

    static func concurrentPromisesClean(_ text: String) -> [SalesAction] {
        guard text.utf8.count <= 2048, !text.contains("?") else { return [] }
        // Exact prefilter: `conjunction` requires either [.!;] or ASCII "and".
        var hasJoinHint = false
        for b in text.utf8 {
            if b == 0x2E || b == 0x21 || b == 0x3B { hasJoinHint = true; break }
        }
        if !hasJoinHint && !containsLowerASCII(text, needle: "and") { return [] }
        let ns = text as NSString
        let joins = conjunction.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !joins.isEmpty, joins.count <= 8 else { return [] }
        var start = text.startIndex, parts = [String]()
        parts.reserveCapacity(joins.count + 1)
        for match in joins {
            guard let range = Range(match.range, in: text) else { return [] }
            parts.append(String(text[start..<range.lowerBound]))
            start = range.upperBound
        }
        parts.append(String(text[start...]))
        var list = [SalesAction]()
        list.reserveCapacity(parts.count)
        for part in parts {
            let cleanPart = cleanWhitespace(part)
            if let action = parseClean(cleanPart), !action.proposal {
                list.append(action)
            } else if let previous = list.last,
                      let action = parseClean((previous.actor == .team ? "We will " : "I will ") + cleanPart),
                      !action.proposal {
                list.append(action)
            } else { return [] }
        }
        return list
    }

    static func replyDate(_ input: String) -> String? {
        groups(dateReply, in: input)?[1]
    }

    static func correctedDate(_ input: String, replacing prior: String) -> String? {
        guard input.utf8.count <= 2048 else { return nil }
        let clean = cleanWhitespace(input)
        guard containsLowerASCII(clean, needle: "make that") else { return nil }
        if let change = groupsClean(correction, in: clean) { return change[1] }
        // Borrow only a day from this very action. A bare number cannot
        // introduce a date, inherit an AM/PM designator or invent a zone.
        guard let change = groupsClean(clockCorrection, in: clean), let original = groups(timedDay, in: prior) else { return nil }
        return "\(original[1]) \(original[2]) \(change[1])"
    }

    /// Match the negated promise to its actual actor and object before retracting it.
    static func retractedAction(_ input: String) -> SalesAction? {
        guard !input.contains("?") else { return nil }
        return retractedActionClean(cleanWhitespace(input))
    }

    static func retractedActionClean(_ clean: String) -> SalesAction? {
        guard !clean.contains("?") else { return nil }
        if let fw = firstWordLowerASCII(clean), fw != "actually" && fw != "i" && fw != "we" {
            return nil
        }
        guard containsLowerASCII(clean, needle: "can") || containsLowerASCII(clean, needle: "won") ||
                containsLowerASCII(clean, needle: "will") else { return nil }
        guard let parts = groupsClean(retraction, in: clean) else { return nil }
        return parseClean("\(parts[1]) will \(parts[2])")
    }

    static func parse(_ input: String) -> SalesAction? {
        guard input.utf8.count <= 2048 else { return nil }
        return parseClean(cleanWhitespace(input))
    }

    static func parseClean(_ clean: String) -> SalesAction? {
        guard clean.utf8.count <= 2048, !clean.isEmpty else { return nil }
        let fw = firstWordLowerASCII(clean)
        if fw == nil || fw == "does" || fw == "would" || fw == "will" {
            if let match = groupsClean(available, in: clean) {
                return SalesAction(label: "Meet", actor: .joint, deadline: match[1], proposal: true)
            }
        }
        if let fw, !expressionFirstWords.contains(fw) { return nil }
        guard let match = groupsClean(expression, in: clean) else { return nil }
        let subject = match[1].lowercased(), verb = match[2].lowercased(), object = match[3].lowercased()
        let proposal = !(subject == "i'll" || subject == "we'll" || subject == "i will" ||
                         subject == "we will" || subject == "i am going to" || subject == "we are going to")
        if object.isEmpty && !(verb == "meet" || verb == "follow up" || verb == "reconnect" ||
                               verb == "sync" || verb == "sign" || verb == "talk" ||
                               verb == "call" || verb == "join") { return nil }
        let actor: Actor
        if subject.hasSuffix(" you") { actor = .buyer }
        else if subject.hasSuffix(" we") || subject == "let's" { actor = .joint }
        else if subject.hasPrefix("we") { actor = .team }
        else { actor = .speaker }
        let label = verb.prefix(1).uppercased() + verb.dropFirst() + (object.isEmpty ? "" : " " + object)
        return SalesAction(label: label, actor: actor, deadline: match[4], proposal: proposal)
    }
}
