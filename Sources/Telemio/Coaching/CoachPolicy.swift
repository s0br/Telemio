import Foundation

/// Prompt state belongs to a single playback pass on one audio track.
struct CoachPolicy: Sendable {
    enum Frequency: String, Codable, CaseIterable, Sendable { case essential, balanced, all }

    private var lastTime = 0.0
    private var until = 0.0
    private var shownAt = 0.0
    private var shown: String?
    private var watermark = -Double.infinity
    private var dismissedAt = -Double.infinity
    private var dismissedTopic: SalesIntelligence.Kind?

    mutating func reset() { self = CoachPolicy() }
    mutating func resume() { until = 0 }
    func isSnoozed(at time: Double) -> Bool { time >= until - 60 && time < until }

    mutating func snooze(at time: Double) {
        until = time + 60
        shown = nil
    }

    mutating func dismiss(_ cue: SalesIntelligence.Cue) {
        dismissedAt = max(lastTime, cue.line.end)
        dismissedTopic = cue.kind
        shown = nil
    }

    mutating func choose(_ cues: [SalesIntelligence.Cue], at time: Double, frequency: Frequency,
                         sellers: Set<String>, buyers: Set<String>) -> SalesIntelligence.Cue? {
        guard time.isFinite, time >= 0 else { return nil }
        if time < lastTime - 0.05 { reset() }
        lastTime = time
        guard !isSnoozed(at: time) else { return nil }

        var best: SalesIntelligence.Cue?
        var bestScore = -1
        var previous: SalesIntelligence.Cue?
        // Eligible cues are bounded by caption count and by source time.
        for cue in cues {
            let end = cue.line.end
            guard cue.status == .open || cue.status == .missed, end >= watermark, end > dismissedAt,
                  end <= time, time - end <= 18, end > cue.line.start, cue.line.start >= 0,
                  (cue.reply?.end ?? end) <= time else { continue }
            if dismissedTopic == cue.kind, end < dismissedAt + 10 { continue }
            let speaker = cue.line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            if !speaker.isEmpty && sellers.contains(where: { $0.caseInsensitiveCompare(speaker) == .orderedSame }) { continue }
            let buyer = !speaker.isEmpty && buyers.contains(where: { $0.caseInsensitiveCompare(speaker) == .orderedSame })
            guard let score = Self.rank(cue.kind, frequency: frequency, confirmedBuyer: buyer) else { continue }
            if cue.id == shown { previous = cue }
            if score > bestScore || (score == bestScore && end > (best?.line.end ?? 0)) {
                best = cue
                bestScore = score
            }
        }
        if let previous, let best, previous.id != best.id,
           (previous.kind == best.kind && time - shownAt < 7 ||
            time - shownAt < 3 && ![.pricing, .blocker, .deferral].contains(best.kind)) {
            return previous
        }
        if best?.id != shown {
            shownAt = time
            shown = best?.id
            if let best { watermark = best.line.end }
        }
        return best
    }

    static func rank(_ kind: SalesIntelligence.Kind, frequency: Frequency, confirmedBuyer: Bool) -> Int? {
        let base: Int = switch kind {
        case .pricing, .blocker, .deferral: 5
        case .evaluation, .comparison, .authority, .implementation: 4
        case .nextStep, .timing, .clarification, .value: 3
        case .discovery: 1
        }
        let score = confirmedBuyer ? base : max(1, base - 1)
        let minimum: Int = switch frequency {
        case .essential: 4
        case .balanced: 2
        case .all: 1
        }
        return score >= minimum ? score : nil
    }
}
