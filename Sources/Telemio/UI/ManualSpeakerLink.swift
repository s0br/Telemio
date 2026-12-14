import SwiftUI

/// A link is a review of one caption at one frame. A speaker name or a tile
/// position alone cannot establish a link to any other turn.
enum TurnLinkAction: Equatable {
    case stale, findFace, findTurn, expired, attach, detach

    static func evaluate(_ event: ReactionEvent, line: TranscriptLine?, track: Int,
                         now: Double, visible: Bool, live: Bool, seeking: Bool) -> Self {
        guard event.valid, let line, event.anchor == SalesAnchor(line), now.isFinite, track > 0,
              event.track == nil || event.track == track else { return .stale }
        if event.track == track { return .detach }
        guard !seeking, now >= event.end && now <= event.end + 1 else {
            return live ? .expired : .findTurn
        }
        return visible ? .attach : .findFace
    }
}

struct ManualSpeakerLink: View {
    @ObservedObject var s: Session
    let event: ReactionEvent
    let line: TranscriptLine?
    let track: Int

    private var action: TurnLinkAction {
        let visible = s.currentFrame?.faces.contains { $0.id == track } == true
        return TurnLinkAction.evaluate(event, line: line, track: track, now: s.time,
                                       visible: visible, live: s.mode == .live, seeking: s.seekPending)
    }

    var body: some View {
        Group {
            switch action {
            case .attach:
                Button("Link turn to track \(track)", systemImage: "link") {
                    s.linkReaction(event, to: track)
                }.deskControl("reaction.link", "Confirm this turn belongs to track \(track)")
                    .help("Only link a turn if you recognize its speaker in this frame.")
            case .detach:
                Button("Unlink turn", systemImage: "link.badge.minus") {
                    s.linkReaction(event, to: nil)
                }.deskControl("reaction.unlink", "Remove the link to this turn")
            case .findTurn:
                Button("Find speaker frame", systemImage: "viewfinder") {
                    s.pause()
                    s.seek(min(s.duration, event.end + 0.05))
                }.disabled(s.seekPending)
                    .deskControl("reaction.findTurn", "Seek to the last words before linking")
            case .findFace: Text("Select a visible face at this turn.")
            case .expired: Text("Live turn passed · no link")
            case .stale: Text("Turn changed · review the transcript")
            }
        }
        .font(.system(size: 11, weight: .medium))
        .buttonStyle(.plain)
        .foregroundStyle(action == .attach || action == .findTurn ? HUDStyle.aqua : HUDStyle.secondary)
    }
}

/// One turn at a time. No automatic scan of other speakers or the entire file.
struct SpeakerLinkPanel: View {
    @ObservedObject var s: Session
    let revision: Int
    @Binding var review: SpeakerLinker.Review
    let replay: (Double) -> Void

    private struct Request: Equatable {
        let scope: SpeakerLinker.Scope
        let index: Int
        let experimental: Bool
        let revision: Int
        let prior: TurnLink?
    }

    @State private var selection: Int?
    @State private var experimental = false
    @State private var completed: Request?
    @State private var inspection: SpeakerLinker.Inspection?
    @State private var inspected: SpeakerLinker.Sample?
    @State private var notice = ""

    private var request: Request? {
        guard let selection, s.lines.indices.contains(selection) else { return nil }
        let anchor = SalesAnchor(s.lines[selection])
        return Request(scope: s.speakerLinkScope, index: selection, experimental: experimental,
                       revision: revision, prior: s.speakerLinks.first { $0.anchor == anchor })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("Experimental timing suggestions", isOn: $experimental)
                    .toggleStyle(.switch).controlSize(.small)
                    .deskControl("speaker.suggest", "Compare mouth movement and audio timing for this turn")
                Spacer()
                Button("Undo") {
                    review.undo(scope: s.speakerLinkScope, links: s.speakerLinks,
                                canRestore: s.canUndoReaction, restore: s.undoReaction)
                    notice = ""
                    inspected = nil
                }.disabled(s.seekPending || !review.canUndo(scope: s.speakerLinkScope, links: s.speakerLinks,
                                                           canRestore: s.canUndoReaction))
                    .keyboardShortcut("z", modifiers: .command)
                    .deskControl("speaker.undo", "Undo speaker link decision")
            }
            Text(experimental
                 ? "Compare one turn with the audio mix. Dubbing and off-camera voices can mislead. Precision needs independent labels."
                 : "Choose a caption and inspect a face. Confirm only the speaker you recognize. Names and roles stay unchanged.")
                .foregroundStyle(HUDStyle.secondary).font(.caption)
            HStack(alignment: .top, spacing: 14) {
                captions.frame(width: 229)
                Divider()
                if let current = request, current == completed, let inspection {
                    ScrollView {
                        details(inspection)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onChange(of: s.transcriptRevision) { _, _ in selection = nearestTurn }
        .task(id: request) {
            guard let current = request else { return }
            review.resetIfNeeded(current.scope)
            inspected = nil
            notice = ""
            inspection = nil
            let lines = s.lines
            let frames = s.speakerLinkFrames
            let trace = s.voice
            let job = Task.detached(priority: .userInitiated) {
                SpeakerLinker.inspect(scope: current.scope, line: lines[current.index], lines: lines,
                                      prior: current.prior, frames: frames, trace: trace,
                                      experimental: current.experimental)
            }
            let result = await withTaskCancellationHandler(operation: { await job.value },
                                                           onCancel: { job.cancel() })
            guard !Task.isCancelled, current == request else { return }
            inspection = result
            completed = current
        }
    }

    private var nearestTurn: Int? {
        s.lines.firstIndex { $0.end >= s.time - 0.1 } ?? s.lines.indices.last
    }

    private var captions: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(s.lines.indices, id: \.self) { index in
                        let line = s.lines[index]
                        Button { selection = index } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(HUDTime.precise(line.start)).monospacedDigit()
                                    Text(verbatim: line.speaker.isEmpty ? "Unassigned" : line.speaker).lineLimit(1)
                                }.font(.caption).foregroundStyle(HUDStyle.aqua)
                                Text(verbatim: line.text).lineLimit(2).multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(7)
                            .background(HUDStyle.aqua.opacity(selection == index ? 0.14 : 0),
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).id(index)
                            .accessibilityAddTraits(selection == index ? .isSelected : [])
                    }
                }.padding(.trailing, 6)
            }
            .onAppear {
                selection = nearestTurn
                if let selection { scroll.scrollTo(selection, anchor: .center) }
            }
        }
    }

    private func details(_ item: SpeakerLinker.Inspection) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(HUDTime.precise(item.anchor.start) + " – " + HUDTime.precise(item.anchor.end))
                    .monospacedDigit()
                Spacer()
                Button("Replay") { replay(item.anchor.start) }
                    .deskControl("speaker.replay", "Replay the selected turn with a lead-in")
            }
            if let prior = item.prior {
                HStack {
                    Text(item.priorVerified ? "Linked to track \(prior.track)" : "Prior link unavailable in this scan")
                        .foregroundStyle(item.priorVerified ? HUDStyle.aqua : HUDStyle.gold)
                    Spacer()
                    Button("Unlink") { commit(item, sample: nil) }.disabled(s.seekPending)
                        .deskControl("speaker.unlink", "Remove this turn’s link")
                }
            }
            if let assessment = item.assessment {
                evidence(assessment)
            }
            if let warning = item.warning {
                Text(warning).foregroundStyle(HUDStyle.gold)
            }
            if let suggestion = item.suggested {
                if review.isRejected(item) {
                    Text("Suggestion rejected for this turn.").foregroundStyle(HUDStyle.secondary)
                } else if item.prior?.track != suggestion.track || !item.priorVerified {
                    HStack {
                        Button("Inspect suggested track \(suggestion.track)") { inspect(suggestion) }
                            .deskControl("speaker.inspect", "Inspect suggested face in the source frame")
                        Button("Reject") {
                            review.reject(item)
                            inspected = nil
                        }.deskControl("speaker.reject", "Reject the suggestion without changing this turn")
                    }
                }
            }
            if !item.samples.isEmpty {
                Menu(item.prior == nil ? "Choose a track manually" : "Edit linked track") {
                    ForEach(item.samples, id: \.track) { sample in
                        Button("Inspect track \(sample.track) at " + HUDTime.precise(sample.time)) { inspect(sample) }
                    }
                }.fixedSize()
                    .deskControl("speaker.manual", "Choose a visible track to inspect")
            }
            if let inspected, item.samples.contains(inspected) {
                confirmation(item, sample: inspected)
            }
            if !notice.isEmpty { Text(notice).foregroundStyle(HUDStyle.gold) }
            Text("Each link applies to one caption. Save the review to retain confirmed links.")
                .foregroundStyle(HUDStyle.secondary)
        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
    }

    private func evidence(_ value: MouthSynchronization.Assessment) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("100 ms windows · audio \(value.audioBins)/\(value.expectedBins) · best mouth coverage \(value.mouthBins)/\(value.expectedBins)")
            ForEach(value.ranked, id: \.track) { candidate in
                Text(String(format: "Track %d   r %.2f   lag %+d ms   paired %d/%d",
                            candidate.track, candidate.score, candidate.lagMS,
                            candidate.pairedBins, value.expectedBins))
                    .monospacedDigit()
            }
            if !value.ranked.isEmpty {
                Text("r measures correlation. A positive lag means the lips followed the sound.")
                    .foregroundStyle(HUDStyle.secondary)
            }
        }.font(.caption)
    }

    private func inspect(_ sample: SpeakerLinker.Sample) {
        notice = ""
        inspected = sample
        s.pause()
        s.inspectTrack(sample.track)
        s.seek(sample.position)
    }

    @ViewBuilder private func confirmation(_ item: SpeakerLinker.Inspection, sample: SpeakerLinker.Sample) -> some View {
        if s.seekPending {
            ProgressView("Seeking…").controlSize(.small)
        } else if sample.matches(s.currentFrame), s.selected == sample.track,
                  let face = s.currentFrame?.faces.first(where: { $0.id == sample.track }) {
            let suggested = item.suggested == sample && !review.isRejected(item)
            HStack(alignment: .top, spacing: 12) {
                ParticipantDetail(session: s, face: face).frame(width: 180)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Track \(sample.track) · " + HUDTime.precise(sample.time)).monospacedDigit()
                    Button(suggested ? "Accept suggestion" : "Confirm track") {
                        commit(item, sample: sample)
                    }.disabled(item.change(to: sample)?.link == item.prior)
                        .buttonStyle(.borderedProminent)
                        .deskControl("speaker.confirm", "Confirm this visible speaker for this turn only")
                }
            }
        } else {
            Text("Track changed or unavailable. Refresh and inspect the source frame again.")
                .foregroundStyle(HUDStyle.gold)
        }
    }

    private func commit(_ item: SpeakerLinker.Inspection, sample: SpeakerLinker.Sample?) {
        guard request == completed, let change = item.change(to: sample),
              sample?.matches(s.currentFrame) ?? true, s.commitSpeakerLink(change) else {
            notice = "Could not confirm this turn. Check the recording, audio track and caption, then refresh."
            return
        }
        review.record(change)
        inspected = nil
    }
}
