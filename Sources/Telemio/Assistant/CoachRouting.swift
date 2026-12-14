import Foundation

/// This policy only proposes a destination. It cannot ask a model, fetch its
/// catalog, read a key, change a setting or authorize an outbound request.
enum CoachRouting {
    enum Route: Equatable, Hashable, Sendable {
        case onMac
        case jev
        case reasoning
        case none
    }

    struct Advice: Equatable, Sendable {
        let route: Route
        let explanation: String
    }

    private static let liveAnchorWindowSeconds: Double = 30.0
    private static let minimumReasoningDistinctLines = 3
    private static let minimumReasoningWordCount = 25

    static func advise(
        question: String,
        lines: [TranscriptLine],
        wording: Bool,
        standalone: Bool,
        includesSignals: Bool,
        deviceAvailable: Bool,
        jevAllowed: Bool
    ) -> Advice {
        let trimmedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuestion.isEmpty else {
            return Advice(
                route: .none,
                explanation: ""
            )
        }

        if !standalone && lines.isEmpty && !includesSignals {
            return Advice(route: .none, explanation: "")
        }

        let privateRequest = containsAny(["private", "confidential", "offline", "on device", "keep local",
                                          "on mac", "locally", "no cloud", "on this mac"], in: padded(trimmedQuestion))
        if jevAllowed, !privateRequest,
           !includesSignals,
           !wording,
           !standalone,
           lines.count == 1,
           let caption = lines.first,
           isValidAnchorLine(caption), caption.text.utf8.count <= 2_048,
           isClassificationQuestion(trimmedQuestion),
           hasCaptionAmbiguity(caption.text) {
            return Advice(
                route: .jev,
                explanation: "Single ambiguous caption fits an opt-in sales classification check."
            )
        }

        if !standalone, !privateRequest,
           !wording,
           isComplexSummaryOrComparison(trimmedQuestion) {
            if hasSufficientEvidence(in: lines) {
                return Advice(
                    route: .reasoning,
                    explanation: "For a detailed comparison, consider a ChatGPT reasoning model. Review your selection and plan usage first."
                )
            }
            return localOrServerAdvice(
                deviceAvailable: deviceAvailable,
                onMacExplanation: "Start on this Mac. Choose more distinct turns for a detailed comparison."
            )
        }

        return localOrServerAdvice(
            deviceAvailable: deviceAvailable,
            onMacExplanation: "On Mac keeps your selection private and uses no API credits."
        )
    }

    static func anchor(
        _ target: TranscriptLine,
        in lines: [TranscriptLine],
        through limit: Double,
        live: Bool
    ) -> TranscriptLine? {
        guard limit.isFinite, limit >= 0 else {
            return nil
        }

        guard isValidAnchorLine(target) else {
            return nil
        }

        guard target.end <= limit else {
            return nil
        }

        if live, target.end < limit - liveAnchorWindowSeconds {
            return nil
        }

        var matchedLine: TranscriptLine?
        for candidate in lines {
            guard candidate == target else { continue }

            if matchedLine != nil {
                return nil
            }
            matchedLine = candidate
        }

        return matchedLine
    }

    private static func localOrServerAdvice(
        deviceAvailable: Bool,
        onMacExplanation: String
    ) -> Advice {
        if deviceAvailable {
            return Advice(route: .onMac, explanation: onMacExplanation)
        }
        return Advice(
            route: .none,
            explanation: "No on-device model is available. Use a configured local server instead."
        )
    }

    private static func isValidAnchorLine(_ line: TranscriptLine) -> Bool {
        guard line.start.isFinite,
              line.end.isFinite,
              line.start >= 0,
              line.end > line.start else {
            return false
        }

        // Unassigned local captions are valid evidence about words only.
        return !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func hasSufficientEvidence(in lines: [TranscriptLine]) -> Bool {
        var distinctTexts: Set<String> = []
        var totalWords = 0

        for line in lines {
            let tokens = tokenize(line.text)
            guard !tokens.isEmpty else { continue }
            let normalized = tokens.joined(separator: " ")
            if distinctTexts.insert(normalized).inserted {
                totalWords += tokens.count
                if distinctTexts.count >= minimumReasoningDistinctLines && totalWords >= minimumReasoningWordCount { return true }
            }
        }

        return false
    }

    private static func isClassificationQuestion(_ question: String) -> Bool {
        let value = padded(question)
        guard !containsAny(["how should", "follow up", "write", "draft", "emotion", "mood", "lying", "feel", "intent"], in: value) else { return false }
        let wantsCategory = containsAny(["classify", "categorize", "is this", "is it", "what kind", "what type", "was that"], in: value)
        let salesTerm = containsAny(["sales exchange", "objection", "sales move", "clarification", "request for information",
                                     "proposal", "next step", "sales topic", "blocker", "decline", "evaluation"], in: value)
        return wantsCategory && salesTerm
    }

    private static func hasCaptionAmbiguity(_ text: String) -> Bool {
        let value = padded(text)
        let pivot = containsAny(["but", "however", "unless", "on the other hand", "except that"], in: value)
        let tentative = containsAny(["i m not sure", "i am not sure", "might", "maybe", "could we",
                                     "possibly", "wondering", "it depends", "we re unsure"], in: value)
        let pricing = containsAny(["price", "pricing", "cost", "budget", "discount", "fee", "fees", "per seat"], in: value)
        let negotiation = pricing && text.contains("?") &&
            containsAny(["lower", "flexible", "negotiable", "reduce", "work with", "discount"], in: value)
        let salesReference = pricing || containsAny(["plan", "pilot", "demo", "trial", "approval", "legal", "rollout",
            "proposal", "contract", "terms", "integration", "timing", "renewal", "go ahead", "sign off", "proceed"], in: value)
        return negotiation || (salesReference && (tentative || pivot))
    }

    private static func isComplexSummaryOrComparison(_ question: String) -> Bool {
        let value = padded(question)
        return containsAny(["compare", "contrast", "reconcile", "synthesize", "detailed summary", "analyze the trade offs",
                            "summarize the entire", "what changed between", "find contradictions"], in: value)
    }

    private static func tokenize(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func padded(_ text: String) -> String {
        " " + tokenize(text).joined(separator: " ") + " "
    }

    private static func containsAny(_ phrases: [String], in value: String) -> Bool {
        phrases.contains { value.contains(" " + $0 + " ") }
    }
}

extension CoachRouting {
    static let followUp = "Suggest one short follow-up question I can ask aloud. Use only the checked words and cite the turn."
    static let classify = "What kind of sales exchange is this? Is it an objection or a request for information?"

    /// Local advice only. A recommendation never reserves usage or authorizes dispatch.
    static func recommend(question: String, lines: [TranscriptLine], wording: Bool,
                          standalone: Bool, includesSignals: Bool, deviceAvailable: Bool,
                          live: Bool, through time: Double, usage: JevUsage?) -> Advice {
        func select(_ jevAllowed: Bool) -> Advice {
            advise(question: question, lines: lines, wording: wording, standalone: standalone,
                   includesSignals: includesSignals, deviceAvailable: deviceAvailable,
                   jevAllowed: jevAllowed)
        }
        let candidate = select(true)
        guard candidate.route == .jev else { return candidate }
        guard let usage, lines.count == 1, let target = lines.first,
              !live || anchor(target, in: lines, through: time, live: true) != nil,
              let request = try? JevReview(lines: lines, index: 0, context: false, reaction: false),
              (try? usage.check(request)) != nil else { return select(false) }
        return Advice(route: .jev, explanation:
            "Jev can classify this ambiguous turn. One caption · estimated reserve \(JevReview.cost(request.reserve)). Review before sending.")
    }
}
