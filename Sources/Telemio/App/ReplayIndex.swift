import Foundation

extension Session {
    var replayMoments: [ReplayMoment] {
        guard mode == .recording else { return [] }
        if let cachedMoments { return cachedMoments }
        var values = tilts + voice.quietMoments
        values += events.compactMap { ReplayMoment.movement($0, through: through) }
        values += reactionMoments(reviewedReactions)
        for mark in marks {
            values.append(ReplayMoment(id: "b-" + mark.id.uuidString, kind: .note,
                                       start: mark.time, end: mark.time, title: mark.label,
                                       detail: "Bookmark placed by the reviewer."))
        }
        var seen = Set<String>()
        let ready = values.filter { $0.replayRange(in: duration) != nil && seen.insert($0.id).inserted }
            .sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        cachedMoments = ready
        return ready
    }

    private func reactionMoments(_ entries: [ReactionEvent]) -> [ReplayMoment] {
        entries.compactMap { event in
            guard var cue = ReplayMoment.reaction(event, lines: lines) else { return nil }
            if let line = event.anchor?.resolve(in: lines) {
                if !line.speaker.isEmpty { cue.source = line.speaker + " · Transcript" }
                if options.audioContext {
                    cue.context = ReactionContext.details(for: line, track: nil, epoch: nil, movements: [],
                        audio: voice.recent(at: line.end, span: min(12, line.end - line.start) + 6))
                }
            }
            return cue
        }
    }

    var timelineMoments: [ReplayMoment] {
        if options.timeline == .observations { return replayMoments }
        if let cachedCoach { return cachedCoach }
        guard mode == .recording || mode == .live else { return [] }
        let observations = mode == .live
            ? reactionMoments(reviewedReactions.filter { $0.end <= time && time - $0.end <= 30 }) +
                events.filter { time - $0.end <= 30 }.compactMap { ReplayMoment.movement($0, through: time) }
            : replayMoments
        let ready = ConversationCoach.build(turns:coachTurns, roles:SearchRoles(sellers:sellers.union([me]),buyers:buyers),
            observations:observations, options:options, duration:duration, hasTranscript:!lines.isEmpty)
        if mode == .recording { cachedCoach = ready }
        return ready
    }

    func replay(_ cue: ReplayMoment) {
        guard mode == .recording, timelineMoments.contains(cue) || replayMoments.contains(cue),
              let span = cue.replayRange(in: duration), player.currentItem != nil, mediaStillMatches else { return }
        replayFocus = cue.id
        playInterval(start: span.lowerBound, end: span.upperBound, repeating: false)
    }
}
