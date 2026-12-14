import Foundation

enum ReactionTimeline {
    struct Transition: Equatable, Sendable {
        let from: ReactionEvent
        let to: ReactionEvent
    }

    /// A turn is indivisible. Validation also applies after import, undo and
    /// relink. A changed or ambiguous turn can never inherit a previous edit.
    static func visible(suggestions: [ReactionEvent], review: ReactionReview,
                        lines: [TranscriptLine], through time: Double) -> [ReactionEvent] {
        guard time >= 0 else { return [] }
        var replacements: [String: ReactionEvent] = [:]
        for edit in review.edits where edit.decision != .suggested {
            replacements[edit.id] = edit
        }
        var result: [ReactionEvent] = []
        var seen = Set<String>()
        func append(_ event: ReactionEvent) {
            guard event.decision != .dismissed, event.valid,
                  event.end <= time, seen.insert(event.id).inserted else { return }
            if let anchor = event.anchor {
                guard event.start == anchor.start, event.end == anchor.end,
                      anchor.resolve(in: lines) != nil else { return }
            } else {
                guard event.evidence == .reviewer, event.decision == .accepted else { return }
            }
            result.append(event)
        }
        for suggestion in suggestions {
            append(replacements[suggestion.id] ?? suggestion)
        }
        // Keep manual notes and verified older recognizer results even when the
        // current recognizer would abstain. The same digest must still resolve.
        for edit in review.edits where replacements[edit.id] == edit {
            append(edit)
        }
        return ordered(result)
    }

    private static func ordered(_ events: [ReactionEvent]) -> [ReactionEvent] {
        events.sorted { a, b in
            if a.end == b.end { return a.start < b.start }
            return a.end < b.end
        }
    }

    private struct Scope: Hashable {
        let speaker: String
        let topic: String
        let track: Int?
    }

    private static func scope(_ event: ReactionEvent, lines: [TranscriptLine]) -> Scope? {
        let topic = event.topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !topic.isEmpty else { return nil }
        // Never group two unknown voices by the text of a placeholder.
        if let anchor = event.anchor {
            guard let turn = anchor.resolve(in: lines) else { return nil }
            let speaker = turn.speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !["", "unknown", "unknown speaker", "unidentified", "unassigned", "speaker", "observer"].contains(speaker)
            else { return nil }
            return Scope(speaker: speaker, topic: topic, track: event.track)
        }
        guard event.track != nil, event.evidence == .reviewer else { return nil }
        return Scope(speaker: "", topic: topic, track: event.track)
    }

    /// Recent cues only. A history row remains seekable after its HUD cue expires.
    static func current(in events: [ReactionEvent], lines: [TranscriptLine] = [],
                        at time: Double, maxAge: Double = 8) -> [ReactionEvent] {
        guard time.isFinite, maxAge.isFinite, maxAge > 0 else { return [] }
        var result: [ReactionEvent] = []
        var latest = Set<Scope>()
        for event in ordered(events).reversed()
            where event.valid && event.decision != .dismissed && event.end <= time {
            guard time - event.end < maxAge else { break }
            if let scope = scope(event, lines: lines), !latest.insert(scope).inserted { continue }
            if !event.resolved { result.append(event) }
        }
        return result.reversed()
    }

    /// Changes of expressed wording, never interpolation across silence, a
    /// known scene break, uncertain speaker, simultaneous turns or reused tile.
    static func transitions(in events: [ReactionEvent], lines: [TranscriptLine],
                            maxGap: Double = 30, breaks: [Double] = []) -> [Transition] {
        guard maxGap >= 0, maxGap.isFinite else { return [] }
        var result: [Transition] = []
        var previous: [Scope: ReactionEvent] = [:]
        var ambiguousUntil: [Scope: Double] = [:]
        for event in ordered(events) where event.valid && event.decision != .dismissed {
            guard let key = scope(event, lines: lines) else { continue }
            if let boundary = ambiguousUntil[key], event.start < boundary {
                ambiguousUntil[key] = event.end
                continue
            }
            if let prior = previous[key] {
                if event.start < prior.end {
                    previous[key] = nil
                    ambiguousUntil[key] = event.end
                    continue
                }
                if event.start - prior.end <= maxGap,
                   !breaks.contains(where: { $0 > prior.start && $0 < event.end }),
                   (event.resolved ? prior.label == event.label : prior.label != event.label) {
                    result.append(Transition(from: prior, to: event))
                }
            }
            if event.resolved {
                if previous[key]?.label == event.label { previous[key] = nil }
            } else {
                previous[key] = event
            }
        }
        return result
    }
}
