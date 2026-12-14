import SwiftUI

private func cueAccent(_ cue: SalesIntelligence.Cue) -> Color {
    switch cue.status { case .open: return HUDStyle.aqua; case .missed: return HUDStyle.gold; case .addressed, .resolved: return HUDStyle.secondary }
}

struct CoachPromptCard: View {
    @ObservedObject var s: Session
    let cue: SalesIntelligence.Cue
    let live: Bool
    let canReplay: Bool
    let replay: () -> Void
    let ask: () -> Void
    let dismiss: () -> Void
    let snooze: () -> Void
    let rate: (Bool) -> Void
    @State private var showEvidence = false
    @State private var rating: Bool?

    private var accent: Color { cueAccent(cue) }
    private var statusText: String {
        if s.guidance.modelSelected { return "On-device AI" }
        if s.guidance.refining { return "Refining…" }
        if live { return "Live" }
        switch cue.status { case .open: return "Open"; case .missed: return "Missed"; case .addressed: return "Addressed"; case .resolved: return "Resolved" }
    }
    private func speaker(_ line: TranscriptLine) -> String {
        let trimmed = line.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unassigned" : trimmed
    }
    private func submit(_ useful: Bool) { rating = useful; rate(useful) }
    private func box(_ r: CGFloat) -> RoundedRectangle { RoundedRectangle(cornerRadius: r, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(cue.kind.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(accent).lineLimit(1)
                Spacer(minLength: 4)
                Text(statusText).font(.system(size: 10, weight: .medium)).foregroundStyle(live ? HUDStyle.aqua : HUDStyle.secondary)
            }
            if s.guidance.evidence.count > 1 {
                Text("\(s.guidance.evidence.count) related turns · \(s.goalsEnabled ? s.goal : "Conversation")")
                    .font(.caption.weight(.medium)).foregroundStyle(HUDStyle.secondary).lineLimit(1)
            }
            Text(cue.question).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Button { showEvidence.toggle() } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: "text.quote").font(.system(size: 10))
                        Text("\(speaker(cue.line)) · \(HUDTime.clock(cue.line.start))").font(.system(size: 10.5, weight: .medium)).monospacedDigit().lineLimit(1)
                        Spacer(minLength: 4)
                        Text("Why ask?").font(.system(size: 10, weight: .semibold)).foregroundStyle(accent)
                    }.foregroundStyle(HUDStyle.secondary)
                    Text(cue.line.text).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.84)).lineLimit(2).multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 8).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.05), in: box(7))
                .overlay(box(7).strokeBorder(Color.white.opacity(0.1), lineWidth: 1)).contentShape(box(7))
            }
            .accessibilityIdentifier("coach.prompt.evidence").accessibilityLabel("Evidence for quoted turn")
            .help("Inspect quote and reasoning")
            .popover(isPresented: $showEvidence, arrowEdge: .trailing) { evidencePopover }
            HStack(spacing: 4) {
                pill("Ask AI", icon: "sparkles", tint: HUDStyle.aqua, id: "coach.prompt.ask", label: "Ask AI", help: "Open Ask AI for this turn", action: ask)
                if canReplay {
                    pill("Replay", icon: "gobackward", tint: HUDStyle.aqua, id: "coach.prompt.replay",
                         label: "Replay turn", help: "Replay with a lead-in and the next few seconds", action: replay)
                        .overlay {
                            if s.previewPress == "coach.prompt.replay" {
                                box(6).stroke(HUDStyle.aqua, lineWidth: 2)
                                Image(systemName: "cursorarrow").font(.body).foregroundStyle(.white)
                                    .shadow(radius: 2).offset(x: 14, y: 10)
                            }
                        }
                }
                Spacer(minLength: 2)
                icon(rating == true ? "hand.thumbsup.fill" : "hand.thumbsup", tint: rating == true ? HUDStyle.aqua : HUDStyle.secondary, id: "coach.prompt.useful", label: "Useful", help: "Useful") { submit(true) }
                icon(rating == false ? "hand.thumbsdown.fill" : "hand.thumbsdown", tint: rating == false ? HUDStyle.gold : HUDStyle.secondary, id: "coach.prompt.notUseful", label: "Not useful", help: "Not useful") { submit(false) }
                pill("60s", icon: "clock", tint: .white.opacity(0.82), id: "coach.prompt.snooze", label: "Snooze 60 seconds", help: "Snooze coaching for 60 seconds", action: snooze)
                icon("xmark", tint: .white.opacity(0.82), id: "coach.prompt.dismiss", label: "Dismiss", help: "Dismiss for this turn", action: dismiss)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.plain)
        .background(Color.black.opacity(0.46), in: box(10))
        .overlay(box(10).strokeBorder(accent.opacity(0.32), lineWidth: 1))
        .accessibilityElement(children: .contain).accessibilityIdentifier("coach.prompt.card")
        .onChange(of: cue.id) { showEvidence = false; rating = nil }
    }

    private var evidencePopover: some View {
        ScrollView { evidenceContent }
            .frame(width: 370, height: 400).buttonStyle(.plain).preferredColorScheme(.dark)
    }

    var evidenceContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(cue.kind.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(accent)
                Spacer()
                Text(HUDTime.clock(cue.line.start)).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(HUDStyle.secondary)
            }
            Text(cue.question).font(.system(size: 13.5, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
            Text(cue.reason).font(.callout).foregroundStyle(HUDStyle.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(s.guidance.evidence.enumerated()), id: \.offset) { _, line in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(speaker(line)).fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        Button {
                            showEvidence = false
                            s.replayTurn(line)
                        } label: {
                            Label(HUDTime.precise(line.start), systemImage: "play.fill").monospacedDigit()
                        }.disabled(!s.canReplayTurn(line)).foregroundStyle(HUDStyle.aqua)
                    }
                    Text(verbatim: line.text).fixedSize(horizontal: false, vertical: true)
                    if line == cue.line && live && line.speaker.isEmpty && s.goalsEnabled {
                        Button("Review speaker and wording") {
                            showEvidence = false
                            s.reviewLine(line)
                        }.foregroundStyle(HUDStyle.aqua)
                    }
                }
                .padding(9).background(.white.opacity(line == cue.line ? 0.095 : 0.045), in: box(6))
            }
            CoachContextView(s: s, line: cue.line)
            Divider().overlay(Color.white.opacity(0.12))
            HStack(spacing: 6) {
                if canReplay { pill("Replay", icon: "play.fill", tint: HUDStyle.aqua, id: "coach.evidence.replay", label: "Jump to replay", help: "Jump to \(HUDTime.clock(cue.line.start))") { showEvidence = false; replay() } }
                Spacer(minLength: 4)
                pill("Useful", icon: rating == true ? "hand.thumbsup.fill" : "hand.thumbsup", tint: rating == true ? HUDStyle.aqua : HUDStyle.secondary, id: "coach.evidence.useful", label: "Useful", help: "Mark cue as useful") { submit(true) }
                pill("Not useful", icon: rating == false ? "hand.thumbsdown.fill" : "hand.thumbsdown", tint: rating == false ? HUDStyle.gold : HUDStyle.secondary, id: "coach.evidence.notUseful", label: "Not useful", help: "Mark cue as not useful") { submit(false) }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pill(_ title: String, icon: String, tint: Color, id: String, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) { Image(systemName: icon).font(.system(size: 10, weight: .semibold)); Text(title).font(.system(size: 11, weight: .medium)) }
                .foregroundStyle(tint).padding(.horizontal, 7).frame(height: 24)
                .background(tint.opacity(0.14), in: box(6))
                .overlay(box(6).strokeBorder(tint.opacity(0.28), lineWidth: 1)).contentShape(box(6))
        }.accessibilityIdentifier(id).accessibilityLabel(label).help(help)
    }

    private func icon(_ name: String, tint: Color, id: String, label: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 11, weight: .medium)).foregroundStyle(tint).frame(width: 24, height: 24)
                .background(Color.white.opacity(0.07), in: box(6)).contentShape(box(6))
        }.accessibilityIdentifier(id).accessibilityLabel(label).help(help)
    }
}

struct CoachOverlayBanner: View {
    let prompt: CoachStream.Prompt

    var copy: (String, String, Color) {
        switch prompt {
        case .sales(let cue): (cue.kind.title, cue.question, cueAccent(cue))
        case .delivery(let cue): ("Turn coaching", cue.title, cue.urgent ? HUDStyle.gold : HUDStyle.aqua)
        case .nudge(let item) where item.kind == .checkIn:
            ("Check in", "Invite another perspective.", HUDStyle.aqua)
        case .nudge(let item): (item.title, item.question, HUDStyle.aqua)
        }
    }

    var body: some View {
        let (title, question, accent) = copy
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(accent).frame(width: 3, height: 50)
            VStack(alignment: .leading, spacing: 5) {
                Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.6).foregroundStyle(accent).lineLimit(1)
                Text(question).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).frame(minWidth: 350, maxWidth: 1200, minHeight: 90, maxHeight: 90, alignment: .leading)
        .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(accent.opacity(0.42), lineWidth: 1))
        .allowsHitTesting(false).accessibilityElement(children: .combine).accessibilityIdentifier("coach.overlay.banner")
    }
}

struct NudgeCard: View {
    @ObservedObject var s: Session
    let item: ConversationNudge

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(item.title, systemImage: "bubble.left.and.bubble.right")
                .font(.caption.weight(.semibold)).foregroundStyle(HUDStyle.aqua)
            Text(item.question).font(.system(size: 14, weight: .semibold))
            Text(item.reason).font(.callout).foregroundStyle(HUDStyle.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(item.line.speaker) · \(HUDTime.clock(item.line.start))")
                    .font(.caption).foregroundStyle(HUDStyle.secondary).lineLimit(1)
                Text(verbatim: item.line.text).lineLimit(2).font(.callout)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
            HStack {
                if s.canReplayTurn(item.line) {
                    Button("Replay") { s.replayTurn(item.line) }
                        .accessibilityIdentifier("coach.nudge.replay")
                }
                Button("Ask AI") { s.choose(.assistant, coachLine: item.line) }
                Spacer()
                Button("Pause 1 min") { s.guidance.dismissPrompt(.nudge(item), in: s, snooze: true) }
                Button { s.guidance.dismissPrompt(.nudge(item), in: s) } label: {
                    Image(systemName: "xmark").frame(width: 18, height: 18)
                }.accessibilityLabel("Dismiss prompt")
            }.buttonStyle(.plain).font(.caption.weight(.medium)).foregroundStyle(HUDStyle.aqua)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(HUDStyle.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(HUDStyle.aqua.opacity(0.36)))
            .accessibilityIdentifier("coach.nudge")
    }
}
