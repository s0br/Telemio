import SwiftUI

extension Session {
    func canReplayTurn(_ line: TranscriptLine) -> Bool {
        if mode == .live { return rollingReplay?.window()?.range.contains(line.start) == true }
        return mode == .recording && duration > line.start && !seekPending
    }

    func replayTurn(_ line: TranscriptLine) {
        guard mediaStillMatches, canReplayTurn(line), SalesAnchor(line).resolve(in: lines) != nil else {
            message = "That turn is no longer available for replay."
            return
        }
        if mode == .live { replayLive(at: line.start) }
        else { playInterval(start: max(0, line.start - 2), end: min(duration, line.end + 2.5), repeating: false) }
    }
}

/// A separate transcript pass for review. Its replies must never reach the live prompt.
struct TurnReview: View {
    @ObservedObject var s: Session
    @State private var showing = false
    var body: some View {
        Button {
            if s.mode == .recording { s.pause() }
            showing = true
        } label: {
            Label("Turns", systemImage: "text.bubble").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HUDStyle.aqua)
        }
        .buttonStyle(.plain).accessibilityIdentifier("coach.turns")
        .help("Review sales questions, concerns and possible replies")
        .popover(isPresented: $showing, arrowEdge: .leading) {
            TurnList(s: s, close: { showing = false })
        }
    }
}

private struct TurnList: View {
    @ObservedObject var s: Session
    let close: () -> Void
    private struct Source: Equatable {
        let revision: UUID
        let sellers, buyers: Set<String>
        let live: Bool
        let duration: Double
    }
    @State private var loaded: Source?
    @State private var cues: [SalesIntelligence.Cue] = []
    @State private var unresolved = false
    private var source: Source {
        Source(revision: s.transcriptRevision, sellers: s.coachingSellers, buyers: s.buyers, live: s.mode == .live,
               duration: s.mode == .recording ? s.duration : 0)
    }

    var body: some View {
        let key = source
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(key.live ? "Completed turns" : "Full recording").font(.title3.bold())
                Spacer()
                Toggle("Open only", isOn: $unresolved)
            }
            Text("Based on the words used. Assign roles to check possible responses. Open means no matching reply was found.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if loaded != key {
                ProgressView("Checking turns on this Mac…")
            } else {
                let rows = unresolved ? cues.filter { $0.status == .open || $0.status == .missed } : cues
                if rows.isEmpty { Text("No matching turns.").foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(rows) { cue in
                            HStack {
                                Text(cue.kind.title).font(.headline)
                                Spacer()
                                Text(label(cue.status)).foregroundStyle(HUDStyle.aqua)
                            }
                            quote(cue.line)
                            Text(cue.reason).foregroundStyle(.secondary).font(.callout)
                            if let reply = cue.reply {
                                Text(cue.status == .missed ? "Possible change of subject" : "Related turn").font(.caption.bold())
                                quote(reply)
                            }
                            if cue.status == .open || cue.status == .missed {
                                Text(cue.question).font(.body.weight(.semibold)).foregroundStyle(HUDStyle.aqua)
                            }
                            Divider()
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(18).frame(width: 430, height: 490).preferredColorScheme(.dark)
        .task(id: key) {
            let input = s.lines
            let through = key.live ? s.time : s.duration
            let task = Task.detached(priority: .utility) {
                SalesIntelligence.analyze(input, sellers: key.sellers, buyers: key.buyers, through: through)
            }
            let results = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, key == source else { return }
            cues = key.live ? Array(results.reversed()) : results
            loaded = key
        }
    }

    private func label(_ status: SalesIntelligence.Status) -> String {
        switch status {
        case .open: "Open"
        case .addressed: "Possible reply"
        case .missed: "Check follow-up"
        case .resolved: "Closure language"
        }
    }

    private func quote(_ line: TranscriptLine) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(line.speaker.isEmpty ? "Unassigned" : line.speaker).lineLimit(1)
                Spacer()
                Button {
                    close()
                    s.replayTurn(line)
                } label: {
                    Label(HUDTime.clock(line.start), systemImage: "play.fill").monospacedDigit()
                }.disabled(!s.canReplayTurn(line))
            }
            Text(line.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.padding(9).background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    }
}
