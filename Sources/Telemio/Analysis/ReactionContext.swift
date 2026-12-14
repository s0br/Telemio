import Foundation

/// Observations around a turn, never votes for a feeling. The audio lane is
/// always the mixed stream, including when a face is linked to the turn.
enum ReactionContext {
    private static let lookback = 6.0
    private static let opening = 4.0

    /// Compare the start of the turn with the preceding mix, even for long captions.
    static func details(for line: TranscriptLine, track: Int? = nil, epoch: UInt64? = nil,
                        movements: [MotionEvent] = [], voice: VoiceTrace?) -> [String] {
        let end = min(line.end, line.start + opening)
        let samples = voice?.recent(at: end, span: end - line.start + lookback) ?? []
        return details(for: line, track: track, epoch: epoch, movements: movements, audio: samples)
    }

    static func details(for line: TranscriptLine, track: Int?, epoch: UInt64?,
                        movements: [MotionEvent], audio: [VoicePoint]) -> [String] {
        guard line.start.isFinite, line.end.isFinite, line.start >= 0, line.end > line.start else { return [] }
        var facts = [String]()
        if let track, let epoch, epoch > 0 {
            for item in movements where item.track == track && item.sourceEpoch == epoch &&
                item.start >= line.start && item.end <= line.end && item.isConfirmed(through: line.end) {
                switch item.category {
                case .smileShape: facts.append("Possible smile · both corners rose as the mouth widened")
                case .headTurn: facts.append("Head turned during the turn")
                case .headNod: facts.append("Possible nod during the turn")
                case .headShake: facts.append("Possible head shake during the turn")
                case .lean: facts.append("Lean changed during the turn")
                default: continue
                }
                break
            }
        }
        let samples = audio.filter { $0.time > line.start - lookback && $0.time <= line.end && $0.time <= line.start + opening }
        guard let first = samples.first else { return facts }
        switch first.source {
        case .file, .application: break
        default: return facts
        }
        guard zip(samples, samples.dropFirst()).allSatisfy({ $1.follows($0) }),
              samples.allSatisfy({ $0.quiet(below: -45) != nil }) else { return facts }
        if let pause = pauseDuration(samples, at: line.start) {
            facts.append(String(format: "%.1f s pause in meeting audio", pause))
        }
        let before = samples.filter { $0.time > line.start - 3 && $0.time <= line.start }
        let during = samples.filter { $0.time >= line.start + 0.1 - 1e-6 }
        if let reference = pitch(before), let current = pitch(during) {
            let ratio = current / reference
            if ratio >= 1.2 || ratio <= 1 / 1.2 {
                facts.append(String(format: "Mix pitch %@ · %.0f to %.0f Hz", ratio > 1 ? "rose" : "fell", reference, current))
            }
        }
        return facts
    }

    private static func pitch(_ samples: [VoicePoint]) -> Double? {
        let values = samples.compactMap(\.usablePitch).sorted()
        guard values.count >= 10, values.count * 2 >= samples.count,
              values[3 * values.count / 4] <= values[values.count / 4] * 1.25 else { return nil }
        return values[values.count / 2]
    }

    private static func pauseDuration(_ samples: [VoicePoint], at start: Double) -> Double? {
        var previous: VoicePoint?
        var onset: Double?
        for sample in samples {
            defer { previous = sample }
            if sample.quiet(below: -45) == true {
                if let previous, previous.quiet(below: -45) == false { onset = previous.refinedQuietStart }
            } else {
                if let onset, abs(sample.refinedQuietEnd - start) <= 0.35,
                   sample.refinedQuietEnd - onset >= 0.6 {
                    return sample.refinedQuietEnd - onset
                }
                onset = nil
            }
        }
        return nil
    }
}
