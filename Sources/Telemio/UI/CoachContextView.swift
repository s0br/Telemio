import SwiftUI

/// Load nearby measurements only when the evidence popover is open. A speaker
/// guess cannot bind facial movement to the author of a caption.
struct CoachContextView: View {
    @ObservedObject var s: Session
    let line: TranscriptLine
    @State private var notes: [String] = []
    @State private var loaded: Key?

    private struct Key: Equatable {
        let line: TranscriptLine
        let transcript, review: UUID
        let visual, audio: Bool
        let valid: Bool
    }

    var body: some View {
        let key = Key(line: line, transcript: s.transcriptRevision, review: s.reactionRevision,
                      visual: s.options.visualContext && s.options.showReactions,
                      audio: s.options.audioContext,
                      valid: !s.seekPending && !s.evidenceTrackChanged && s.time >= line.end)
        Group {
            if key.valid, loaded == key, !notes.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Around this turn").font(.headline)
                    ForEach(notes, id: \.self) { text in
                        Text(text).font(.callout).foregroundStyle(HUDStyle.secondary)
                    }
                    Text("The question comes from the conversation. Audio describes the meeting mix.")
                        .font(.caption).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true)
            } else { Color.clear.frame(height: 1) }
        }
        .task(id: key) {
            guard key.valid, s.mediaStillMatches else { return }
            let anchor = SalesAnchor(line)
            let turns = s.lines, links = s.speakerLinks, movements = s.events, audio = s.voice
            let reactions = s.reviewedReactions
            let store = s.speakerLinkFrames, live = s.mode == .live
            let trace = live ? s.trace : []
            let buffer = s.rollingReplay
            let values = await Task.detached(priority: .utility) {
                guard anchor.resolve(in: turns) == key.line else { return [String]() }
                var result: [String] = []
                if key.visual {
                    for item in reactions where item.anchor == anchor && item.valid && item.decision != .dismissed &&
                        item.end <= key.line.end && item.start >= key.line.start {
                        let prefix = item.evidence == .reviewer ? "Reviewer" : item.evidence == .expressed ? "Stated" : "Possible wording"
                        let text = prefix + " · " + (item.resolved ? "Resolved · " : "") + item.label.title
                        if !result.contains(text) { result.append(text) }
                    }
                }
                let matching = links.filter { $0.anchor == anchor }
                if key.visual, matching.count == 1, let link = matching.first, link.track > 0,
                   link.sampleTime >= key.line.start, link.sampleTime < key.line.end,
                   let frame = live ? (trace.first { $0.time == link.sampleTime } ?? buffer?.frame(at: link.sampleTime)?.analysis)
                                    : store.exact(at: link.sampleTime)?.frame,
                   frame.time == link.sampleTime, let epoch = frame.sourceEpoch, epoch > 0,
                   let face = TrackPin(id: link.track, epoch: epoch).face(in: frame),
                   FocusedAnalysis.overlap(link.box, face.box) >= 0.7 {
                    result.append("Reviewed speaker link · Person \(link.track)")
                    result += ParticipantInsights.evidence(for: key.line, track: link.track, epoch: epoch,
                        movements: movements, audio: audio, allowVoice: key.audio, baseline: face)
                } else if key.audio {
                    let end = min(key.line.end, key.line.start + 4)
                    result += ReactionContext.details(for: key.line, track: nil, epoch: nil, movements: [],
                        audio: audio.recent(at: end, span: end - key.line.start + 6))
                }
                return result
            }.value
            guard !Task.isCancelled else { return }
            loaded = key
            notes = values
        }
    }
}
