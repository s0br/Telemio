import SwiftUI

/// Computation starts when History opens this popover. It never runs on a capture tick.
struct MeetingLearningView: View {
    let s: Session
    @State private var open = false

    var body: some View {
        Button("Compare calls", systemImage: "chart.bar.xaxis") { open = true }
            .disabled(s.busy)
            .accessibilityIdentifier("learning.open")
            .popover(isPresented: $open) {
                LearningReport(s: s, history: s.history, close: { open = false }, promptsOnly: !s.goalsEnabled)
            }
    }
}

private struct LearningReport: View {
    let s: Session
    let history: [Review]
    let close: () -> Void
    let promptsOnly: Bool
    private struct Filter: Equatable, Sendable {
        var goal = ""
        var topic = MeetingLearning.Topic.objection
    }
    @State private var filter = Filter()
    @State private var prompts = false
    @State private var model: MeetingLearning?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Across meetings").font(.title2.bold())
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            if !promptsOnly {
                Picker("Compare", selection: $prompts) {
                    Text("Sales outcomes").tag(false)
                    Text("Coaching feedback").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
            }
            if let model {
                if !promptsOnly {
                    HStack {
                        Picker("Goal", selection: $filter.goal) {
                            Text("All goals").tag("")
                            ForEach(model.goals, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        if !prompts {
                            Picker("Buyer cue", selection: $filter.topic) {
                                ForEach(MeetingLearning.Topic.allCases, id: \.self) { Text($0.title).tag($0) }
                            }
                        }
                    }
                }
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if prompts || promptsOnly { feedback(model) } else { outcomes(model) }
                        Divider()
                        Text("Full history · \(model.duplicates) duplicate saves, \(model.unlinked) unlinked and \(model.disputed) disputed meetings excluded.")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { ProgressView() }
        }
        .frame(width: 500, height: 472, alignment: .topLeading)
        .padding(18).background(HUDStyle.panel).tint(HUDStyle.aqua).preferredColorScheme(.dark)
        .task(id: filter) {
            let selected = filter
            let work = Task.detached(priority: .userInitiated) { [history] in
                MeetingLearning(history, topic: selected.topic, goal: selected.goal.isEmpty ? nil : selected.goal)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled && selected == filter { model = result }
        }
    }

    @ViewBuilder private func outcomes(_ model: MeetingLearning) -> some View {
        let total = model.count { _ in true }
        Text("\(model.examples.count) of \(model.closed) closed meetings with a confirmed cue")
            .font(.headline).foregroundStyle(HUDStyle.aqua)
        Text("\(model.unknown) open or unknown · \(model.conflicts) conflicts · \(model.unreviewed) awaiting cue review")
            .font(.caption).foregroundStyle(.secondary)
        if model.examples.isEmpty {
            Text("In Review & outcome, open Transcript evidence and confirm the buyer cue and any seller proposal. Save the review and mark the outcome Won or Lost.")
        } else {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                GridRow { Text("Reviewed meeting"); Text("Won (\(total.wins))"); Text("Lost (\(total.losses))") }
                    .font(.caption.bold()).foregroundStyle(.secondary)
                counts("Seller proposal followed", model.count { $0.response != nil }, total)
                counts("Next step agreed", model.count { $0.row.agreed == true },
                       model.count { $0.row.agreed != nil })
                counts("Follow-up completed", model.count { $0.row.followUpStatus == .completed },
                       model.count { $0.row.followUpStatus != .unknown })
                counts("Review corrected", model.count { $0.corrections > 0 }, total)
            }
            if total.wins < 3 || total.losses < 3 {
                Text("Small sample. Review individual calls before comparing groups.").foregroundStyle(HUDStyle.gold)
            }
            Text("One confirmed cue before a decision per meeting. A proposal counts only when it is the next marker within 60 seconds and confirmed. Next steps and follow-ups count only marked statuses. These counts do not explain a sale.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Open the original recording with matching captions to replay its timestamps.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(model.examples) { example in
                Divider()
                meeting(example.row)
                turn(example.cue.label, anchor: example.cue.turn, in: example.row)
                if let reply = example.response { turn(reply.label, anchor: reply.turn, in: example.row) }
                Text("Follow-up · \(example.row.followUpStatus.rawValue)    Corrections · \(example.corrections)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func counts(_ title: String, _ group: MeetingLearning.Count, _ total: MeetingLearning.Count) -> some View {
        GridRow {
            Text(title)
            Text(total.wins == 0 ? "—" : "\(group.wins)/\(total.wins)")
            Text(total.losses == 0 ? "—" : "\(group.losses)/\(total.losses)")
        }.monospacedDigit()
    }

    @ViewBuilder private func feedback(_ model: MeetingLearning) -> some View {
        Text("Which prompts helped?").font(.headline).foregroundStyle(HUDStyle.aqua)
        if model.conflicts > 0 {
            Text("Excluded \(model.conflicts) meetings with unresolved reviews.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if model.feedback.isEmpty {
            Text("Rate suggestions during a call and save the review to compare feedback here.")
        } else {
            Text("One vote per prompt category per meeting. Mixed ratings stay separate. A helpful rating does not establish a sales outcome.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(model.feedback) { group in
                Divider()
                Text(group.kind.title).font(.headline)
                Text("Current prompt · \(group.kind.question)").font(.callout).foregroundStyle(.secondary)
                Text("\(group.helpful) helpful · \(group.unhelpful) unhelpful · \(group.mixed) mixed · \(group.samples.count) meetings")
                    .font(.callout).monospacedDigit()
                DisclosureGroup("Review ratings") {
                    ForEach(group.samples) { sample in
                        meeting(sample.row)
                        ForEach(sample.ratings.indices, id: \.self) { i in
                            let rating = sample.ratings[i]
                            turn(rating.helpful ? "Helpful" : "Unhelpful", anchor: rating.anchor, in: sample.row,
                                 promptTime: rating.time)
                        }
                    }
                }
            }
        }
    }

    private func meeting(_ row: Review) -> some View {
        HStack {
            Text(verbatim: row.title).lineLimit(1).fontWeight(.semibold)
            Spacer()
            if !promptsOnly { Text(row.salesOutcome.rawValue).font(.callout).foregroundStyle(HUDStyle.aqua) }
            Button("Review") {
                guard let current = s.history.first(where: { $0.id == row.id && $0.updatedAt == row.updatedAt }) else { return }
                close()
                s.reviewToEdit = current
            }.buttonStyle(.link)
        }
    }

    @ViewBuilder private func turn(_ title: String, anchor: SalesAnchor?, in row: Review, promptTime: Double? = nil) -> some View {
        if let anchor {
            let attached = s.mode == .recording && s.activeReview?.id == row.id &&
                s.activeReview?.updatedAt == row.updatedAt && !s.transcriptChanged && s.mediaStillMatches
            let line = attached ? anchor.resolve(in: s.lines) : nil
            HStack {
                Text(title).font(.callout)
                if line != nil {
                    Button(HUDTime.precise(anchor.start)) {
                        close()
                        s.seekArchivedEvidence(anchor, in: row)
                    }.buttonStyle(.link)
                } else {
                    Text(HUDTime.precise(anchor.start)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if let line { Text(verbatim: line.text).font(.callout).textSelection(.enabled) }
        } else if let promptTime {
            Text("\(title) · \(HUDTime.precise(promptTime)) · Source unavailable")
                .font(.callout).foregroundStyle(.secondary)
        } else { Text(title).font(.callout) }
    }
}
