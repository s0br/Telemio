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
                                          "on mac", "locally", "no cloud", "on this mac", "on my mac",
                                          "don t send", "do not send", "don t share", "do not share",
                                          "without sending", "without sharing", "local only", "avoid cloud"], in: padded(trimmedQuestion))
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
                          live: Bool, through time: Double, usage: JevUsage?,
                          focused: Bool = false, chatGPTBytes: @autoclosure () -> Int? = nil) -> Advice {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard wording || trimmed.utf8.count <= 4_096 else {
            return Advice(route: .none, explanation: "Shorten your question to 4,096 bytes before choosing a model.")
        }
        // A coach prompt can offer a secondary fixed-choice check. It must
        // never send the free-form question to the classification endpoint.
        let classification = focused && trimmed == followUp
        func select(_ jevAllowed: Bool) -> Advice {
            advise(question: classification && jevAllowed ? classify : question,
                   lines: lines, wording: wording, standalone: standalone,
                   includesSignals: includesSignals, deviceAvailable: deviceAvailable,
                   jevAllowed: jevAllowed)
        }
        let candidate = select(true)
        if candidate.route == .reasoning {
            guard time.isFinite, lines.allSatisfy({ isValidAnchorLine($0) && $0.end <= time }) else {
                return Advice(route: .none, explanation: "Check the time range and select completed turns.")
            }
            // The current draft has already passed AssistantApproval's byte
            // limit. A missing draft after choosing a destination means stop.
            if let bytes = chatGPTBytes() {
                guard bytes > 0 else {
                    return Advice(route: .none, explanation: "Check your model settings or shorten the selection before review.")
                }
                return Advice(route: .reasoning, explanation:
                    "Compare \(lines.count) turns with ChatGPT · \(bytes) request bytes. Check plan usage before approving.")
            }
            return candidate
        }
        guard candidate.route == .jev, let usage, lines.count == 1, let target = lines.first,
              anchor(target, in: lines, through: time, live: live) != nil,
              let request = try? JevReview(lines: lines, index: 0, context: false, reaction: false)
        else { return candidate.route == .jev ? select(false) : candidate }
        do {
            try usage.check(request)
        } catch JevError.budget {
            let fallback = select(false)
            return Advice(route: fallback.route,
                          explanation: "Jev would exceed your local cap. " + fallback.explanation)
        } catch {
            return select(false)
        }
        let remaining = usage.daily - usage.attempts
        let credits = usage.monthly - usage.total
        return Advice(route: .jev, explanation:
            "Optional classification of one ambiguous turn · \(JevReview.cost(request.reserve)) estimated. \(remaining) attempts left today and \(credits) tokens available this month. Review before sending.")
    }
}
