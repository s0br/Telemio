import Foundation

/// Only typed wording and canonical topics cross into the call overlay. Never
/// render the cue's quote, free-form note, speaker name or motion description.
struct ParticipantBadge: Equatable {
    enum Kind { case interest, concern, question, statement, note }

    let kind: Kind
    let title: String
    let source: String
    let reviewed: Bool

    init?(_ cue: ParticipantCue) {
        if cue.origin == .sync, cue.reaction == nil, !cue.resolved, cue.repeatCount > 1,
           let line = cue.matchedQuestion, line.end == cue.end, line.text == cue.quote,
           let question = ParticipantBadge(question: line, tentativeSpeaker: true) {
            self = question
            return
        }
        guard cue.origin != .visual, !cue.resolved, let event = cue.reaction,
              !event.resolved, event.decision != .dismissed, event.end == cue.end else { return nil }
        let attribution = cue.origin == .sync ? "Speaker? · " : ""
        switch event.evidence {
        case .expressed: source = attribution + "Stated"
        case .tentative: source = attribution + "Possible"
        case .reviewer:
            guard cue.origin == .note, event.decision == .accepted else { return nil }
            source = "Note"
        }
        reviewed = event.decision == .accepted && cue.origin == .linked
        if event.evidence == .reviewer {
            kind = .note
        } else {
            switch event.label {
            case .interested, .curious, .enthusiastic, .hopeful, .satisfied: kind = .interest
            case .concerned, .frustrated, .hesitant, .skeptical, .confused, .annoyed: kind = .concern
            default: kind = .statement
            }
        }
        // A reviewer can enter any string. Accept only an exact vocabulary
        // item, even if a longer private note happens to contain that word.
        let topic = ReactionExtractor.topic(in: event.topic)
        let label = event.label.title
        guard !topic.isEmpty, topic == event.topic else { title = label; return }
        switch event.label {
        case .interested: title = "Interested in " + topic
        case .concerned: title = (topic == "ROI" ? topic : topic.capitalized) + " concern"
        case .frustrated, .annoyed, .happy, .satisfied, .disappointed, .impatient: title = label + " with " + topic
        case .reassured, .overwhelmed, .surprised, .bored: title = label + " by " + topic
        default: title = label + " about " + topic
        }
    }

    init?(question line: TranscriptLine, tentativeSpeaker: Bool = false) {
        guard line.text.utf8.count <= 2048,
              line.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?"),
              ConversationCoach.turns([line]).first?.question == true else { return nil }
        let topic = ReactionExtractor.topic(in: line.text)
        guard !topic.isEmpty else { return nil }
        kind = .question
        title = (topic == "ROI" ? topic : topic.capitalized) + " question"
        source = tentativeSpeaker ? "Speaker?" : ""
        reviewed = false
    }
}

/// Playback-only. Resolve the latest explicit link per visible track, including
/// non-questions so a later turn retires a previous question. Session changes
/// reactionRevision on transcript edits, link changes, undo and source changes.
final class ParticipantLinkIndex {
    struct Turn {
        let anchor: SalesAnchor
        let line: TranscriptLine
        let name: String?
        let question: ParticipantBadge?
    }

    private var revision: UUID?
    private var tracks = [Int: [TurnLink]]()
    private var facts = [SalesAnchor: Turn]()

    private func firstPast<T>(_ items: [T], _ time: Double, start: (T) -> Double) -> Int {
        var lo = 0, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if start(items[mid]) <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func turn(_ anchor: SalesAnchor, lines: [TranscriptLine]) -> Turn? {
        if let cached = facts[anchor] { return cached }
        // CaptionTrack is start-ordered. Include the full SalesAnchor match
        // tolerance, refusing pathological piles of coincident captions.
        let lo = firstPast(lines, anchor.start - 0.001) { $0.start }
        let hi = firstPast(lines, anchor.start + 0.001) { $0.start }
        guard hi > lo, hi - lo <= 32, let line = anchor.resolve(in: Array(lines[lo..<hi])),
              SalesAnchor(line) == anchor else { return nil }
        let speaker = line.speaker.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let value = Turn(anchor: anchor, line: line, name: speaker.isEmpty ? nil : String(speaker.prefix(24)),
                         question: ParticipantBadge(question: line))
        facts[anchor] = value
        return value
    }

    func visible(frame: AnalysisFrame, now: Double, revision: UUID, links: [TurnLink],
                 lines: [TranscriptLine], frameAt: (Double) -> AnalysisFrame?) -> [Int: Turn] {
        guard let epoch = frame.sourceEpoch, epoch > 0, (0..<0.35).contains(now - frame.time) else { return [:] }
        if self.revision != revision {
            self.revision = revision
            facts.removeAll()
            let unique = Dictionary(grouping: links, by: \.anchor).values.compactMap { group -> TurnLink? in
                guard group.count == 1, let link = group.first, link.track > 0,
                      link.anchor.start >= 0, link.anchor.end.isFinite, link.anchor.end > link.anchor.start,
                      link.sampleTime >= link.anchor.start, link.sampleTime <= link.anchor.end + 1 else { return nil }
                return link
            }
            tracks = Dictionary(grouping: unique, by: \.track).mapValues { $0.sorted { $0.anchor.start < $1.anchor.start } }
        }

        var result = [Int: Turn]()
        for face in frame.faces {
            guard let candidates = tracks[face.id] else { continue }
            let end = firstPast(candidates, frame.time) { $0.anchor.start }
            guard end > 0 else { continue }
            let link = candidates[end - 1]
            let pin = TrackPin(id: face.id, epoch: epoch)
            guard now - link.anchor.end < 8, link.sampleTime <= frame.time,
                  end < 2 || candidates[end - 2].anchor.end <= link.anchor.start,
                  pin.face(in: frame) != nil,
                  let original = frameAt(link.sampleTime), original.time == link.sampleTime,
                  let reference = pin.face(in: original), FocusedAnalysis.overlap(reference.box, link.box) >= 0.7,
                  let fact = turn(link.anchor, lines: lines) else { continue }
            result[face.id] = fact
        }
        return result
    }
}

struct ParticipantLabel: Equatable {
    let name: String
    let badge: ParticipantBadge?

    init(track: Int, time: Double, cue: ParticipantCue?, turn: ParticipantLinkIndex.Turn?,
         showReactions: Bool, floating: Bool) {
        let person = "Person \(track)"
        let name = floating ? person : turn?.name ?? person
        if showReactions, let turn, let question = turn.question, time >= turn.anchor.end,
           turn.anchor.end > (cue?.end ?? -.infinity) {
            self.name = name
            badge = question
        } else if showReactions, let cue, let reaction = ParticipantBadge(cue) {
            // Never lend a linked speaker's name to another turn or a timing guess.
            self.name = cue.origin != .sync && turn?.anchor == cue.reaction?.anchor ? name : person
            badge = reaction
        } else if let turn, time < turn.anchor.end {
            self.name = name
            badge = nil
        } else if showReactions, let question = turn?.question {
            self.name = name
            badge = question
        } else {
            self.name = person
            badge = nil
        }
    }
}

extension Session {
    func linkedTurns(_ frame: AnalysisFrame?) -> [Int: ParticipantLinkIndex.Turn] {
        guard let frame, mode == .recording, options.labels, !seekPending, !liveEnded,
              frame.sourceEpoch == currentFrame?.sourceEpoch, !speakerLinks.isEmpty else { return [:] }
        return participantLinks.visible(frame: frame, now: time, revision: reactionRevision, links: speakerLinks,
                                        lines: lines) { speakerLinkFrames.exact(at: $0)?.frame }
    }
}
