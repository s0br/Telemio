import SwiftUI

/// Visible history has no interpolated state. Unassigned statements always
/// occupy a different section from a selected participant's own annotations.
struct ReactionLaneContent {
    /// Scrubbing exposes only elapsed labels. The replay axis and its
    /// navigation menu include the whole file, even after a backward seek.
    let history: [ReactionEvent]
    let unlinkedHistory: [ReactionEvent]
    let entries: [ReactionEvent]
    let unlinked: [ReactionEvent]
    let through: Double
    let cursor: Double
    let start: Double

    init(events: [ReactionEvent], track: Int?, time: Double, span: Double,
         live: Bool = false, duration: Double? = nil) {
        let now = time.isFinite ? max(0, time) : 0
        let full = !live && duration?.isFinite == true && (duration ?? 0) > 0
        let upper = full ? max(now, duration ?? 0) : now
        let length = min(live ? 30 : .greatestFiniteMagnitude, span.isFinite ? max(0, span) : 0)
        let lower = full ? 0 : max(0, now - length)
        cursor = now
        through = upper
        start = lower
        let eligible = events.filter { event in
            event.valid && event.decision != .dismissed &&
                Self.time(event) <= upper && (!live || Self.time(event) >= lower)
        }
        let scoped = eligible.filter { track == nil || $0.track == track }
        let pending = track == nil ? [] : eligible.filter { $0.track == nil && $0.anchor != nil }
        history = scoped
        unlinkedHistory = pending
        entries = scoped.filter { Self.time($0) <= now }
        unlinked = pending.filter { Self.time($0) <= now }
    }

    var spoken: String {
        let remaining = history.count - entries.count
        let parts = ["\(entries.count) reactions through \(HUDTime.clock(cursor))",
                     "\(remaining) later", "\(unlinked.count) unlinked turns"]
        return parts.joined(separator: ", ")
    }

    func fraction(_ time: Double) -> CGFloat {
        guard time.isFinite, through > start else { return 0 }
        return CGFloat(min(1, max(0, (time - start) / (through - start))))
    }

    /// Never compare different speakers in the overview, or bridge two
    /// unknown voices just because they were given the same placeholder.
    func transition(to item: ReactionEvent, lines: [TranscriptLine]) -> String? {
        guard let track = item.track, item.decision == .accepted else { return nil }
        let nearby = entries.filter {
            $0.track == track && $0.end >= item.start - 30 && $0.end <= item.end
        }
        let changes = ReactionTimeline.transitions(in: nearby, lines: lines)
        guard let change = changes.last(where: { $0.to == item }), change.from.decision == .accepted else { return nil }
        return change.from.label.title + " → " + (item.resolved ? "Resolved" : item.label.title)
    }

    /// A timestamp alone cannot identify a turn when speakers overlap. Keep
    /// the chosen event through the seek, then only at its paused destination.
    struct Selection {
        let id: String
        let target: Double
        let track: Int?
        let revision: UUID

        func applies(at time: Double, playing: Bool, seeking: Bool, track: Int?, revision: UUID) -> Bool {
            !playing && self.track == track && self.revision == revision &&
                (seeking || abs(time - target) <= 0.001)
        }
    }

    static func latest(_ events: [ReactionEvent], preferring id: String? = nil) -> [ReactionEvent] {
        if let id, let chosen = events.first(where: { $0.id == id }) {
            guard let anchor = chosen.anchor else { return [chosen] }
            return [chosen] + events.filter { $0.id != id && $0.anchor == anchor && $0.track == chosen.track }
        }
        guard let last = events.max(by: { time($0) < time($1) }) else { return [] }
        guard let anchor = last.anchor else { return [last] }
        return events.filter { $0.anchor == anchor && $0.track == last.track }
    }

    static func time(_ event: ReactionEvent) -> Double {
        event.end
    }

    static func target(_ event: ReactionEvent, duration: Double) -> Double {
        min(max(0, duration), time(event) + 0.05)
    }

    static func historyTitle(_ item: ReactionEvent, lines: [TranscriptLine]) -> String {
        let speaker = item.anchor?.resolve(in: lines)?.speaker ?? ""
        let identity = item.anchor == nil ? (item.track.map { "Track \($0)" } ?? "Meeting") :
            (speaker.isEmpty ? "Unknown speaker" : speaker)
        return [HUDTime.precise(item.start), identity, item.captionTitle, item.topic]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var markers: [ReactionEvent] { history.filter { Self.time($0) >= start } }

    func nearest(_ fraction: Double) -> ReactionEvent? {
        guard fraction.isFinite else { return nil }
        let point = start + min(1, max(0, fraction)) * (through - start)
        return markers.min { abs(Self.time($0) - point) < abs(Self.time($1) - point) }
    }
}

private extension ReactionEvent {
    var evidenceTitle: String {
        switch evidence {
        case .expressed: return "Stated"
        case .tentative: return "Possible"
        case .reviewer: return "Reviewer"
        }
    }

    var reactionTint: Color {
        if resolved { return HUDStyle.secondary }
        if decision == .accepted { return HUDStyle.reviewed }
        switch evidence {
        case .expressed: return HUDStyle.aqua
        case .tentative: return HUDStyle.gold
        case .reviewer: return HUDStyle.mint
        }
    }

    var captionTitle: String { resolved ? "Resolved · " + label.title : label.title }
}

/// Popover ownership is scoped to the source and track, never to a tile's
/// screen position. Session independently revalidates the turn on mutation.
struct ReactionLane: View {
    @ObservedObject var s: Session
    let track: Int?
    var span: Double = 30
    var preview = false
    @State private var draft: ReactionDraft?
    @State private var selection: ReactionLaneContent.Selection?

    private var live: Bool { s.mode == .live }
    private var visible: Bool {
        guard let track else { return true }
        return s.currentFrame?.faces.contains { $0.id == track } == true
    }

    private func edit(_ event: ReactionEvent?) {
        if !live { s.pause() }
        draft = ReactionDraft(event: event, track: track, revision: s.transcriptRevision,
                              epoch: s.currentFrame?.sourceEpoch, time: event?.start ?? s.time)
    }

    private func seek(_ event: ReactionEvent) {
        guard !live else { return }
        s.pause()
        let target = ReactionLaneContent.target(event, duration: s.duration)
        selection = .init(id: event.id, target: target, track: track, revision: s.transcriptRevision)
        s.seek(target)
    }

    private var projection: ReactionLaneContent {
        if live && s.liveEnded {
            return ReactionLaneContent(events: [], track: track, time: s.time, span: span, live: true)
        }
        let duration: Double? = live ? nil : s.duration
        let all = s.reactions(for: nil, through: duration)
        let source: [ReactionEvent]
        if let track {
            let linked = s.reactions(for: track, through: duration)
            source = linked + all.filter { $0.track == nil && $0.anchor != nil }
        } else {
            source = all
        }
        return ReactionLaneContent(events: source, track: track, time: s.time,
                                   span: span, live: live, duration: duration)
    }

    var body: some View {
        let content = projection
        let applies = selection?.applies(at: s.time, playing: s.playing, seeking: s.seekPending,
                                         track: track, revision: s.transcriptRevision) ?? false
        let chosen = applies ? selection?.id : nil
        let primary = s.seekPending ? [] : ReactionLaneContent.latest(content.entries, preferring: chosen)
        let pending = s.seekPending ? [] : ReactionLaneContent.latest(content.unlinked, preferring: chosen)
        let current = chosen != nil && pending.first?.id == chosen ? pending.first : (primary.first ?? pending.first)
        let keepSelection = selection == nil || (applies && (s.seekPending || current?.id == chosen))
        VStack(alignment: .leading, spacing: 6) {
            if preview {
                HStack {
                    Text("Reactions").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(live ? "Live" : "\(content.history.count) in replay")
                        .font(.system(size: 11)).foregroundStyle(HUDStyle.secondary)
                }
            } else {
                title(content, current: current)
            }
            if s.transcriptChanged {
                Text("Saved turns changed · check links").font(.caption).foregroundStyle(HUDStyle.gold)
            }
            plot(content)
            if let track, let item = primary.first, track == item.track,
               let transition = content.transition(to: item, lines: s.lines) {
                Text(transition).font(.system(size: 11, weight: .medium)).foregroundStyle(HUDStyle.reviewed)
                    .accessibilityLabel("Reviewed change, " + transition)
            }
            if primary.isEmpty && pending.isEmpty {
                Text(emptyMessage).font(.system(size: 11)).foregroundStyle(HUDStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if preview {
                snapshot(primary.isEmpty ? pending : primary, unlinked: primary.isEmpty)
            } else {
                if !s.lines.isEmpty && !s.liveEnded && DeviceAssistant.available {
                    Button("Review wording on Mac", systemImage: "text.bubble") {
                        s.choose(.assistant, reviewWording: true)
                    }.buttonStyle(.plain).font(.callout).foregroundStyle(HUDStyle.aqua)
                        .accessibilityIdentifier("reactions.reviewOnMac")
                }
                if !primary.isEmpty { turn(primary, unlinked: false) }
                if !pending.isEmpty {
                    if !primary.isEmpty { Divider() }
                    turn(pending, unlinked: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .popover(item: $draft) { value in
            ReactionEditor(s: s, draft: value) { draft = nil }
        }
        .onChange(of: keepSelection) { _, keep in
            if !keep { selection = nil }
        }
        .onDisappear { draft = nil; selection = nil }
        .accessibilityIdentifier("reaction.lane")
    }

    /// ImageRenderer cannot draw AppKit-backed menus or text controls.
    /// It uses the same projections, provenance, timestamps and links.
    @ViewBuilder private func snapshot(_ events: [ReactionEvent], unlinked: Bool) -> some View {
        if let event = events.first {
            let line = event.anchor?.resolve(in: s.lines)
            let scope = event.track.map { "Track \($0)" } ?? (event.anchor == nil ? "Meeting" : "Unlinked")
            HStack {
                Text(unlinked ? "Unlinked turn" : scope)
                if let line { Text(verbatim: line.speaker).lineLimit(1) }
                Spacer()
                if s.time - event.end > 2 { Text("Earlier") }
                Text(HUDTime.clock(event.start)).monospacedDigit()
            }.font(.system(size: 11)).foregroundStyle(HUDStyle.secondary)
            ForEach(Array(events.prefix(2))) { item in
                HStack(spacing: 6) {
                    Text(item.captionTitle).font(.system(size: 12, weight: .semibold)).foregroundStyle(item.reactionTint)
                    Text(verbatim: item.topic).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(item.decision == .accepted ? "Reviewed" : item.evidenceTitle)
                        .foregroundStyle(HUDStyle.secondary)
                }.font(.system(size: 11))
            }
            if let line {
                Text(verbatim: "“" + line.text + "”").lineLimit(1)
                    .font(.system(size: 11)).foregroundStyle(HUDStyle.secondary)
            }
        }
    }

    private var emptyMessage: String {
        if live && s.liveEnded { return "Live context ended." }
        if s.seekPending { return "Finding this frame…" }
        if let track {
            if !visible { return "Pinned · no current reaction evidence" }
            return "No reviewed wording or notes for Person \(track)."
        }
        if preview || live { return "No reaction marked through this point." }
        if s.lines.isEmpty { return "Add captions or mark your impression with +." }
        return s.reviewedReactions.isEmpty ? "No expressed reactions found in these captions. Use + to add your own note." :
            "No earlier reactions. Use History to jump to the next one."
    }

    private func title(_ content: ReactionLaneContent, current: ReactionEvent?) -> some View {
        HStack(spacing: 9) {
            Text("Reactions").font(.system(size: 13, weight: .semibold))
            if !live && (!content.history.isEmpty || !content.unlinkedHistory.isEmpty) {
                Menu("History") {
                    ForEach(content.history.reversed()) { item in
                        Button(ReactionLaneContent.historyTitle(item, lines: s.lines)) { seek(item) }
                    }
                    if !content.unlinkedHistory.isEmpty {
                        Divider()
                        Text("Unlinked turns")
                        ForEach(content.unlinkedHistory.reversed()) { item in
                            Button(ReactionLaneContent.historyTitle(item, lines: s.lines)) { seek(item) }
                        }
                    }
                }.fixedSize().controlSize(.small)
                    .deskControl("reaction.history", "Choose a reaction anywhere in the recording")
            }
            Spacer(minLength: 0)
            if let current {
                Button { edit(current) } label: { Image(systemName: "pencil") }
                    .deskControl("reaction.edit", "Edit " + ReactionLaneContent.historyTitle(current, lines: s.lines))
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .help("Edit this reaction (⌥⌘R)")
            }
            Button(action: s.undoReaction) { Image(systemName: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .deskControl("reaction.undo", "Undo reaction change")
                .disabled(!s.canUndoReaction).help("Undo reaction change (⌥⌘Z)")
            Button { edit(nil) } label: { Image(systemName: "plus").foregroundStyle(HUDStyle.aqua) }
                .keyboardShortcut("r", modifiers: [.command, .option, .shift])
                .deskControl("reaction.add", "Add a reviewer impression")
                .disabled(!visible || s.seekPending || s.liveEnded || s.time <= 0)
                .help("Add an impression at the playhead (⌥⇧⌘R)")
        }
        .font(.system(size: 13, weight: .medium)).buttonStyle(.plain)
    }

    private func plot(_ content: ReactionLaneContent) -> some View {
        HStack(spacing: 6) {
            Text(HUDTime.clock(content.start))
            GeometryReader { geo in
                let markers = content.markers
                Canvas { context, size in
                    let middle = size.height / 2
                    context.hudLine(CGPoint(x: 0, y: middle), CGPoint(x: size.width, y: middle), .white.opacity(0.18))
                    let cursor = content.fraction(content.cursor) * max(0, size.width - 8) + 4
                    context.hudLine(CGPoint(x: cursor, y: 1), CGPoint(x: cursor, y: size.height - 1),
                                    .white.opacity(0.88), width: 1.5)
                    for item in markers {
                        let fraction = content.fraction(ReactionLaneContent.time(item))
                        let x = fraction * max(0, size.width - 8) + 4
                        let point = CGPoint(x: x, y: middle)
                        context.hudDot(point, 3.5, item.end > content.cursor ? HUDStyle.secondary : item.reactionTint)
                        if item.decision == .suggested { context.hudDot(point, 1.5, HUDStyle.panel) }
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                    guard !live, !preview, geo.size.width > 0 else { return }
                    let fraction = Double((value.location.x - 4) / max(1, geo.size.width - 8))
                    if let hit = content.nearest(fraction) {
                        seek(hit)
                    }
                })
                .accessibilityHidden(true)
            }.frame(height: 18)
            Text(live ? "Live" : HUDTime.clock(content.through))
        }.font(.system(size: 10)).monospacedDigit().foregroundStyle(HUDStyle.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(live ? "Recent reactions" : "Full recording reaction timeline")
            .accessibilityValue(content.spoken)
            .help(live ? "Confirmed and suggested changes within the live window." :
                    "Select a marker to seek to the end of a turn. Hollow markers need review.")
    }

    @ViewBuilder
    private func turn(_ events: [ReactionEvent], unlinked: Bool) -> some View {
        if let event = events.first {
            let line = event.anchor?.resolve(in: s.lines)
            let stale = event.anchor != nil && line == nil
            VStack(alignment: .leading, spacing: 5) {
                context(event, line: line, unlinked: unlinked)
                if stale {
                    Text("Evidence unavailable · check the transcript").foregroundStyle(HUDStyle.gold)
                } else {
                    ForEach(events) { item in row(item) }
                    if let line {
                        Text(verbatim: "“" + line.text + "”")
                            .font(.system(size: 11)).foregroundStyle(HUDStyle.secondary)
                            .lineLimit(2).help(line.text)
                    }
                    HStack(spacing: 10) {
                        if let track, event.anchor != nil {
                            ManualSpeakerLink(s: s, event: event, line: line, track: track)
                        }
                        Spacer(minLength: 1)
                        if !live {
                            Button { s.replayReaction(event) } label: { Image(systemName: "play.fill") }
                                .deskControl("reaction.replay", "Replay the exchange").help("Replay with lead-in")
                            Button { s.loopReaction(event) } label: { Image(systemName: "repeat") }
                                .deskControl("reaction.loop", "Loop the exchange").help("Loop this exchange")
                        }
                    }.buttonStyle(.plain).foregroundStyle(HUDStyle.aqua)
                }
            }.font(.system(size: 11, weight: .medium))
        }
    }

    private func context(_ event: ReactionEvent, line: TranscriptLine?, unlinked: Bool) -> some View {
        let speaker = (line?.speaker.isEmpty == false ? line?.speaker : nil) ?? (line == nil ? "Mark" : "Unknown speaker")
        let scope = event.track.map { "Track \($0)" } ?? (event.anchor == nil ? "Meeting" : "Unlinked")
        let earlier = s.time > ReactionLaneContent.time(event) + 2
        return HStack(spacing: 6) {
            Text(unlinked ? "Unlinked turn" : scope).foregroundStyle(unlinked ? HUDStyle.gold : HUDStyle.secondary)
            Text(verbatim: speaker).lineLimit(1)
            Spacer(minLength: 1)
            if earlier { Text("Earlier").foregroundStyle(HUDStyle.secondary) }
            Button(HUDTime.clock(event.start)) { seek(event) }
                .disabled(live).buttonStyle(.plain).monospacedDigit()
                .help("Review the turn at " + HUDTime.precise(event.start))
        }.lineLimit(1).minimumScaleFactor(0.85)
    }

    private func row(_ event: ReactionEvent) -> some View {
        HStack(spacing: 6) {
            Button { edit(event) } label: {
                HStack(spacing: 5) {
                    Text(event.captionTitle).font(.system(size: 12, weight: .semibold)).foregroundStyle(event.reactionTint)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(event.reactionTint.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                    if !event.topic.isEmpty { Text(verbatim: event.topic).foregroundStyle(.white) }
                }.lineLimit(1).minimumScaleFactor(0.86)
            }.help("Edit " + event.captionTitle + " · " + event.topic)
            Spacer(minLength: 1)
            Text(event.evidenceTitle).foregroundStyle(HUDStyle.secondary).font(.system(size: 10))
            if event.decision == .suggested {
                Button { s.reviewReaction(event, decision: .accepted) } label: {
                    Image(systemName: "checkmark").foregroundStyle(HUDStyle.mint)
                }.deskControl("reaction.keep", "Keep " + event.label.title).help("Keep in this review")
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(HUDStyle.mint)
                    .accessibilityLabel("Reviewed")
            }
            Button { s.reviewReaction(event, decision: .dismissed) } label: { Image(systemName: "xmark") }
                .deskControl("reaction.dismiss", "Dismiss " + event.label.title).help("Dismiss this reaction")
        }.buttonStyle(.plain)
    }
}
