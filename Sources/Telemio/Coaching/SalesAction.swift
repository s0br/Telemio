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

    private static func groups(_ expression: NSRegularExpression, in input: String) -> [String]? {
        guard input.utf8.count <= 2048 else { return nil }
        let clean = input.replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let match = expression.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)) else { return nil }
        return (0..<match.numberOfRanges).map { i in
            guard let r = Range(match.range(at: i), in: clean) else { return "" }
            return String(clean[r])
        }
    }

    /// A single caption can contain multiple complete promises. Split only
    /// declarative first-person actions. Never carry an owner across speakers
    /// or reuse a date from a neighboring clause.
    private static let conjunction = try! NSRegularExpression(
        pattern: #"[.!;]\s+(?=(?:i|we)(?:'ll| will) )|(?:,\s*|\s+)and\s+(?:then\s+)?"#,
        options: .caseInsensitive)

    static func concurrentPromises(_ input: String) -> [SalesAction] {
        guard input.utf8.count <= 2048, !input.contains("?") else { return [] }
        let text = input.replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let joins = conjunction.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !joins.isEmpty, joins.count <= 8 else { return [] }
        var start = text.startIndex, parts = [String]()
        for match in joins {
            guard let range = Range(match.range, in: text) else { return [] }
            parts.append(String(text[start..<range.lowerBound]))
            start = range.upperBound
        }
        parts.append(String(text[start...]))
        var list = [SalesAction]()
        for part in parts {
            if let action = parse(part), !action.proposal {
                list.append(action)
            } else if let previous = list.last,
                      let action = parse((previous.actor == .team ? "We will " : "I will ") + part),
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
        if let change = groups(correction, in: input) { return change[1] }
        // Borrow only a day from this very action. A bare number cannot
        // introduce a date, inherit an AM/PM designator or invent a zone.
        guard let change = groups(clockCorrection, in: input), let original = groups(timedDay, in: prior) else { return nil }
        return "\(original[1]) \(original[2]) \(change[1])"
    }

    /// Match the negated promise to its actual actor and object before retracting it.
    static func retractedAction(_ input: String) -> SalesAction? {
        guard !input.contains("?"), let parts = groups(retraction, in: input) else { return nil }
        return parse("\(parts[1]) will \(parts[2])")
    }

    static func parse(_ input: String) -> SalesAction? {
        if let match = groups(available, in: input) {
            return SalesAction(label: "Meet", actor: .joint, deadline: match[1], proposal: true)
        }
        guard let match = groups(expression, in: input) else { return nil }
        let subject = match[1].lowercased(), verb = match[2].lowercased(), object = match[3].lowercased()
        let proposal = !["i'll", "we'll", "i will", "we will", "i am going to", "we are going to"].contains(subject)
        if object.isEmpty && !["meet", "follow up", "reconnect", "sync", "sign", "talk", "call", "join"].contains(verb) { return nil }
        let actor: Actor
        if subject.hasSuffix(" you") { actor = .buyer }
        else if subject.hasSuffix(" we") || subject == "let's" { actor = .joint }
        else if subject.hasPrefix("we") { actor = .team }
        else { actor = .speaker }
        let label = verb.prefix(1).uppercased() + verb.dropFirst() + (object.isEmpty ? "" : " " + object)
        return SalesAction(label: label, actor: actor, deadline: match[4], proposal: proposal)
    }
}
