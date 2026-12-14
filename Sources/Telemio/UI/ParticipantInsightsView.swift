import SwiftUI

/// The inline control stays cheap while the inspector is closed. A recording
/// pauses on opening so the reviewer can compare turns against a fixed frame.
struct ParticipantInsightsView: View {
    @ObservedObject var s: Session
    let track: Int
    @State private var showing = false

    var body: some View {
        Button {
            if s.mode == .recording && s.playing { s.pause() }
            showing = true
        } label: {
            Label("Insights", systemImage: "person.text.rectangle")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(HUDStyle.aqua)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("participant.insights")
        .help("Review this person’s linked words and visible changes up to the playhead")
        .popover(isPresented: $showing, arrowEdge: .leading) {
            ParticipantHistoryPanel(s: s, track: track)
        }
    }
}

private struct ParticipantHistoryPanel: View {
    @ObservedObject var s: Session
    let track: Int
    @Environment(\.dismiss) private var dismiss

    // Invalidating evidence clears the view immediately. Advancing the live
    // clock merely drops expired rows while the next window is being prepared.
    private struct Scope: Equatable {
        let session: SpeakerLinker.Scope
        let review: UUID
        let pin: TrackPin
        let live: Bool
        let options: ReviewOptions
        let suggestion: String?
    }

    private struct Refresh: Equatable {
        let scope: Scope
        let tick: Double
        let movements, tilts, samples: Int
        let shoulderSample: Double?
    }

    private struct Snapshot {
        let scope: Scope
        let through: Double
        let summary: ParticipantInsights.Summary
        let buffer: ClosedRange<Double>?
    }

    @State private var snapshot: Snapshot?
    @State private var unavailable = false
    @State private var topic: String?

    private var refresh: Refresh? {
        guard s.mode != .idle, !s.liveEnded, !s.seekPending, !s.evidenceTrackChanged,
              s.options.showReactions, s.time.isFinite, let pin = s.focus.pin, pin.id == track,
              let epoch = pin.epoch, epoch > 0 else { return nil }
        if let current = s.currentFrame?.sourceEpoch, current != epoch { return nil }
        let live = s.mode == .live
        let scope = Scope(session: s.speakerLinkScope, review: s.reactionRevision, pin: pin,
                          live: live, options: s.options, suggestion: suggestion?.id)
        return Refresh(scope: scope, tick: live || s.playing ? floor(s.time) : s.time,
                       movements: s.events.count, tilts: s.tilts.count,
                       samples: live ? 0 : s.voice.points.count,
                       shoulderSample: live ? nil : s.stageFrame?.poses.first(where: { $0.track == track })?.time)
    }

    private var suggestion: ParticipantCue? {
        guard s.canSuggestSpeaker, hasSignal,
              let cue = s.reactionFeed.visible(s, frame: s.stageFrame)[track], cue.origin == .sync
        else { return nil }
        return cue
    }

    private var hasSignal: Bool {
        guard let face = s.pinnedFace, face.hasLandmarks, (0.5...1).contains(face.quality),
              let frame = s.stageFrame, (0..<0.35).contains(s.time - frame.time),
              let visible = s.focus.pin?.face(in: frame), visible.hasLandmarks,
              (0.5...1).contains(visible.quality) else { return false }
        return true
    }

    var body: some View {
        let key = refresh
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Person \(track) · Insights").font(.title3.bold())
                    Text(s.mode == .live ? "Live · Last 30 seconds" : "Review through \(HUDTime.clock(s.time))")
                        .font(.callout.monospacedDigit()).foregroundStyle(HUDStyle.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if !s.options.showReactions {
                Text("Enable reaction cues in Settings to review a participant.")
            } else if key == nil || unavailable {
                Text("Evidence unavailable here. Return to a frame from this track.")
            } else if let snapshot, snapshot.scope == key?.scope, snapshot.through <= s.time {
                history(snapshot)
            } else {
                ProgressView("Checking linked evidence…").controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .task(id: key) { await refreshHistory(key) }
        .padding(18)
        .frame(width: 455, height: 515, alignment: .topLeading)
        .foregroundStyle(Color.white)
        .background(HUDStyle.panel)
        .preferredColorScheme(.dark)
        .buttonStyle(.borderless)
        .accessibilityIdentifier("participant.history")
    }

    private func refreshHistory(_ key: Refresh?) async {
        guard let key else { snapshot = nil; return }
        guard key.scope.live || s.mediaStillMatches else {
            snapshot = nil
            unavailable = true
            return
        }
        unavailable = false
        let options = key.scope.options
        let input = ParticipantInsights.Input(pin: key.scope.pin, through: s.time, live: key.scope.live,
            lines: s.lines, links: s.speakerLinks, reactions: s.reviewedReactions,
            movements: s.events, tilts: s.tilts, audio: s.voice, allowVoice: options.audioContext,
            allowVisual: options.visualContext, possible: suggestion, frame: s.stageFrame,
            shoulderRate: options.visualContext && s.selected == track ? s.shoulderRate : nil)
        let store = s.speakerLinkFrames
        let trace = input.live ? s.trace : []
        let buffer = input.live ? s.rollingReplay : nil
        let worker = Task.detached(priority: .userInitiated) {
            ParticipantInsights.build(input) { time in
                if !input.live { return store.exact(at: time)?.frame }
                if let frame = trace.first(where: { $0.time == time }) { return frame }
                // Rolling replay may be disabled or skip frames. Never let a
                // nearby retained picture stand in for the reviewed one.
                guard let frame = buffer?.frame(at: time)?.analysis, frame.time == time else { return nil }
                return frame
            }
        }
        let summary = await withTaskCancellationHandler(operation: { await worker.value },
                                                         onCancel: { worker.cancel() })
        guard !Task.isCancelled, refresh == key, s.time >= input.through else { return }
        if let topic, !summary.topics.contains(topic) { self.topic = nil }
        snapshot = Snapshot(scope: key.scope, through: input.through, summary: summary,
                            buffer: buffer?.window()?.range)
    }

    @ViewBuilder private func history(_ value: Snapshot) -> some View {
        let live = value.scope.live
        let items = value.summary.moments.filter { $0.isAvailable(at: s.time, live: live) }
        let rows = items.filter { topic == nil || $0.topic == topic }
        let linked = items.filter { $0.source == .linked }.count
        let availableTopics = Set(items.lazy.filter { $0.source == .linked }.map(\.topic))
        let topics = value.summary.topics.filter(availableTopics.contains)
        if !hasSignal {
            Label("Low signal · Showing past observations only", systemImage: "video.slash")
                .font(.callout).foregroundStyle(HUDStyle.gold)
        }
        HStack {
            Text(linked == 1 ? "1 confirmed link" : "\(linked) confirmed links").font(.callout.bold())
            Spacer()
            if !topics.isEmpty {
                Picker("Topic", selection: $topic) {
                    Text("All topics").tag(String?.none)
                    ForEach(topics, id: \.self) { name in
                        Text(verbatim: name.capitalized).tag(Optional(name))
                    }
                }.labelsHidden().fixedSize().accessibilityLabel("Filter linked topics")
            }
        }
        if linked == 0 {
            if live {
                Text("Only confirmed links count toward topics. Timing matches expire after a few seconds.")
                    .font(.callout).foregroundStyle(HUDStyle.secondary)
            } else {
                HStack {
                    Text("Use Speaker links to connect captions to this person.")
                        .font(.callout).foregroundStyle(HUDStyle.secondary)
                    Spacer()
                    Button("Open Voice") {
                        dismiss()
                        s.choose(.voices)
                    }.foregroundStyle(HUDStyle.aqua)
                }
            }
        }
        if live && value.buffer == nil {
            Text("Live replay unavailable").font(.caption).foregroundStyle(HUDStyle.secondary)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if topic == nil, let rhythm = value.summary.shoulderRhythm, s.time - value.through <= 1,
                   let frame = s.stageFrame, s.focus.pin?.face(in: frame) != nil,
                   frame.poses.contains(where: { $0.track == track && $0.isStable && $0.matchedFace(in: frame) != nil }) {
                    Label(rhythm, systemImage: "figure.seated.side")
                        .font(.callout).foregroundStyle(HUDStyle.secondary)
                        .help("Visible shoulder movement can be affected by camera motion. This is not a breathing rate.")
                }
                if let change = rows.first(where: { row in
                    guard let from = row.from else { return false }
                    return !live || from >= s.time - 30
                }), let from = change.from, let transition = change.transition {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("REVIEWED CHANGE · \(change.topic.uppercased())").font(.caption.bold())
                        Text(verbatim: transition).font(.headline)
                        HStack {
                            jump("Earlier", at: from, snapshot: value)
                            jump("Later", at: change.start, snapshot: value)
                        }
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(HUDStyle.reviewed)
                    .background(HUDStyle.reviewed.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                }
                if rows.isEmpty {
                    Text("No matching observations through this point.")
                        .font(.callout).foregroundStyle(HUDStyle.secondary)
                }
                ForEach(rows) { row in
                    card(row, snapshot: value)
                    Divider()
                }
                if value.summary.limited {
                    Text("Showing up to 64 recent entries per source. Seek earlier to review older turns.")
                        .font(.caption).foregroundStyle(HUDStyle.secondary)
                }
            }
        }
        Text("Face and posture describe movement. Audio changes belong to the meeting mix.")
            .font(.caption).foregroundStyle(HUDStyle.secondary)
    }

    private func card(_ row: ParticipantInsights.Moment, snapshot value: Snapshot) -> some View {
        let tint: Color = switch row.source {
        case .linked: HUDStyle.mint
        case .reviewer: HUDStyle.reviewed
        case .visible: HUDStyle.aqua
        case .tentative: HUDStyle.gold
        }
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(verbatim: row.source.rawValue).font(.caption.bold()).foregroundStyle(tint)
                Spacer()
                jump("", at: row.start, snapshot: value)
                if !value.scope.live {
                    Button {
                        guard canNavigate(value, to: row.start) else { return }
                        dismiss()
                        s.playInterval(start: max(0, row.start - 2.5), end: min(s.duration, row.end + 2.5),
                                       repeating: false)
                    } label: {
                        Label("Replay", systemImage: "play.fill").foregroundStyle(HUDStyle.aqua)
                    }.help("Play once with surrounding context")
                }
            }
            Text(verbatim: row.title + (row.topic.isEmpty ? "" : " · " + row.topic.capitalized))
                .font(.headline)
            if let summary = row.context {
                Label(summary, systemImage: "waveform.path")
                    .font(.callout).foregroundStyle(HUDStyle.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let earlier = row.repeatedFrom, !value.scope.live || earlier >= s.time - 30 {
                HStack {
                    Text("Same stated reaction on this topic").font(.caption.bold())
                    Spacer()
                    jump("Earlier", at: earlier, snapshot: value)
                }.foregroundStyle(HUDStyle.reviewed)
            }
            if let paceChange = row.paceChange, let prior = row.paceFrom, !value.scope.live || prior >= s.time - 30 {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: paceChange).font(.callout).fixedSize(horizontal: false, vertical: true)
                    jump("Previous turn", at: prior, snapshot: value)
                }.foregroundStyle(HUDStyle.secondary)
            }
            if let quote = row.quote {
                Text(verbatim: "“" + quote + "”").font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let question = row.question {
                Text(verbatim: "Try asking  “" + question + "”").font(.callout).foregroundStyle(HUDStyle.mint)
            }
            if !row.details.isEmpty {
                DisclosureGroup("Evidence") {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(row.details, id: \.self) { detail in
                            Text(verbatim: detail).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(.top, 4)
                }.font(.callout).foregroundStyle(HUDStyle.secondary)
            }
        }
    }

    private func canNavigate(_ value: Snapshot, to time: Double) -> Bool {
        guard value.scope == refresh?.scope, value.through <= s.time, time <= s.time else { return false }
        if value.scope.live { return time >= s.time - 30 }
        guard s.mediaStillMatches else {
            unavailable = true
            return false
        }
        return time <= s.duration
    }

    private func jump(_ label: String, at time: Double, snapshot value: Snapshot) -> some View {
        let live = value.scope.live
        let available = !live || value.buffer?.contains(time) == true
        return Button {
            guard canNavigate(value, to: time) else { return }
            dismiss()
            if live { s.replayLive(at: time) } else { s.seek(time) }
        } label: {
            let stamp = HUDTime.precise(time)
            Text(verbatim: label.isEmpty ? stamp : "\(label) · \(stamp)")
                .font(.callout.monospacedDigit()).foregroundStyle(available ? HUDStyle.aqua : HUDStyle.secondary)
        }
        .disabled(!available)
        .help(!available ? "Outside the live replay buffer" : live ? "Replay this moment" : "Seek to this moment")
    }
}
