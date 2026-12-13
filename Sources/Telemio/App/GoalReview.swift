import SwiftUI

enum MeetingRole: String, CaseIterable, Identifiable {
    case unassigned = "Unassigned", seller = "My team", buyer = "Buyer", selfSpeaker = "Me"
    var id: String { rawValue }
}

extension Session {
    func role(of speaker: String) -> MeetingRole {
        if speaker.isEmpty { return .unassigned }
        if me == speaker { return .selfSpeaker }
        if sellers.contains(speaker) { return .seller }
        return buyers.contains(speaker) ? .buyer : .unassigned
    }

    func assign(_ speaker: String, to role: MeetingRole) {
        guard !speaker.isEmpty else { return }
        if me == speaker { me = "" }
        sellers.remove(speaker)
        buyers.remove(speaker)
        switch role {
        case .buyer: buyers.insert(speaker)
        case .seller: sellers.insert(speaker)
        case .selfSpeaker: me = speaker
        case .unassigned: break
        }
    }
}

struct RolePicker: View {
    @ObservedObject var s: Session
    @State private var custom = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Meeting goal", systemImage: "scope").font(.title2.weight(.semibold))
            ForEach(MeetingCoach.goals, id: \.self) { label in
                Button { s.goal = label } label: {
                    HStack {
                        Image(systemName: s.goal == label ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(s.goal == label ? HUDStyle.aqua : HUDStyle.secondary)
                        Text(label)
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if !MeetingCoach.goals.contains(s.goal) {
                Text(s.goal).fontWeight(.semibold).foregroundStyle(HUDStyle.aqua)
            }
            HStack {
                TextField("Your own objective", text: $custom).onSubmit(setGoal)
                Button("Set", action: setGoal).disabled(custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Divider()
            if !s.speakers.isEmpty {
                Text("Who is speaking?").font(.headline)
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(s.speakers, id: \.self) { speaker in
                            HStack {
                                Text(speaker).lineLimit(1)
                                Spacer()
                                Picker("Role for \(speaker)", selection: Binding(
                                    get: { s.role(of: speaker) }, set: { s.assign(speaker, to: $0) })) {
                                    ForEach(MeetingRole.allCases) { role in Text(role.rawValue).tag(role) }
                                }.labelsHidden().frame(width: 144)
                            }
                        }
                    }
                }.frame(height: min(165, CGFloat(s.speakers.count) * 34))
                Text("Unassigned speakers stay out of the goal analysis.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(s.mode == .live ? "Confirm a quote as Buyer or Me to update your goal." :
                    "Import labelled captions or assign speakers in the transcript to follow this goal.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if s.mode == .recording && !s.lines.isEmpty {
                    HStack {
                        Button("Group voices") { s.showSetup = false; s.choose(.voices) }
                        Button("Edit transcript") { s.showSetup = false; s.choose(.transcript) }
                    }
                }
            }
            HStack {
                Text("Based on words only").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { s.showSetup = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 360)
    }

    private func setGoal() {
        let text = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { s.goal = String(text.prefix(180)); custom = "" }
    }
}

struct CommitmentFields: View {
    @Binding var item: SalesCommitment
    let lines: [TranscriptLine]
    var onSeek: ((Double) -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Next step", systemImage: "calendar.badge.clock").font(.headline)
                Spacer()
                Picker("Status", selection: changed(\.stage)) {
                    ForEach(SalesStage.allCases) { stage in Text(stage.rawValue).tag(stage) }
                }.frame(maxWidth: 230)
            }
            TextField("Action to take", text: changed(\.action))
            HStack {
                TextField("Owner", text: changed(\.owner))
                TextField("When", text: changed(\.deadline))
            }
            ForEach(item.evidence.indices, id: \.self) { i in
                let anchor = item.evidence[i]
                let line = anchor.resolve(in: lines)
                HStack(alignment: .top) {
                    if let onSeek {
                        Button(HUDTime.precise(anchor.start)) { onSeek(anchor.start) }
                            .buttonStyle(.link).monospacedDigit()
                    } else {
                        Text(HUDTime.precise(anchor.start)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text(line.map { "\($0.speaker)  \($0.text)" } ?? "Original words unavailable. Check the recording.")
                        .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(line == nil ? HUDStyle.gold : .white)
                    Button {
                        item.verified = false
                        item.evidence.remove(at: i)
                    } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).help("Detach this reference")
                }.font(.callout)
            }
            Toggle("I checked this next step. Save these details locally.", isOn: $item.verified)
                .toggleStyle(.checkbox)
        }
    }

    private func changed<V>(_ field: WritableKeyPath<SalesCommitment, V>) -> Binding<V> {
        Binding(get: { item[keyPath: field] }, set: { item[keyPath: field] = $0; item.verified = false })
    }
}

struct DealResult: View {
    @Binding var outcome: SalesOutcome
    @Binding var agreed: Bool?
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Actual outcome").font(.headline)
            Picker("Actual outcome", selection: $outcome) {
                ForEach(SalesOutcome.allCases) { value in Text(value.rawValue).tag(value) }
            }.labelsHidden().pickerStyle(.segmented)
            Picker("Next step", selection: $agreed) {
                Text("Unreviewed").tag(Bool?.none)
                Text("Agreed").tag(Bool?.some(true))
                Text("No agreement").tag(Bool?.some(false))
            }.pickerStyle(.segmented)
        }
    }
}

struct GoalNotebook: View {
    @ObservedObject var s: Session
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(s.title).font(.headline).foregroundStyle(.secondary)
                if s.goalsEnabled {
                    Text(s.goal).font(.title3.weight(.semibold)).foregroundStyle(HUDStyle.aqua)
                    let current = s.reviewedSnapshot
                    Text((s.mode == .live ? "Confirmed lines" : "Entire recording") + "  ·  " + current.status)
                    if !current.prompt.isEmpty { Text(current.prompt).foregroundStyle(.secondary) }
                    if s.decisionNeedsReview {
                        Text("The transcript or suggested next step changed. Check the evidence before saving.")
                            .foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
                        Button("Keep my step after review") { s.keepDecision() }
                    }
                    if let draft = current.commitment, draft != s.decision {
                        Button("Use current suggestion") { s.useSuggestion(draft) }
                    }
                    if s.activeReview?.commitment != nil {
                        Button(s.removeSavedDecision ? "Undo removal" : "Remove saved step on save") {
                            s.removeSavedDecision.toggle()
                        }
                    }
                    CommitmentFields(item: $s.decision, lines: s.lines,
                        onSeek: s.mode == .recording ? { t in s.dismiss(); s.seek(t) } : nil)
                        .disabled(s.removeSavedDecision)
                    if !s.removeSavedDecision, let line = s.caption, !s.decision.evidence.contains(SalesAnchor(line)) {
                        Button("Attach caption at \(HUDTime.clock(line.start))") {
                            s.decision.evidence.append(SalesAnchor(line))
                            s.decision.verified = false
                        }
                    }
                    if s.removeSavedDecision {
                        Text("Saving will remove the previous next step. Notes and outcome stay on file.")
                            .font(.caption).foregroundStyle(HUDStyle.gold)
                    } else if s.activeReview?.commitment != nil && !s.decision.verified {
                        Text("The previously verified next step stays on file unless you confirm a replacement.").font(.caption).foregroundStyle(HUDStyle.gold)
                    }
                    Divider()
                    DealResult(outcome: $s.salesOutcome, agreed: $s.agreed)
                }
                Text("Notes").font(.headline)
                TextEditor(text: $s.note).font(.body).frame(height: 84).border(.white.opacity(0.16))
                Text(s.goalsEnabled
                     ? "Saves notes, position, bookmarks, goal, outcome, milestone labels and verified details on this Mac. No audio, video or automatic transcript excerpts."
                     : "Saves notes, position and bookmarks on this Mac. Existing sales details stay unchanged.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(.trailing, 8)
        }.frame(height: s.goalsEnabled ? 485 : 190)
        HStack {
            Spacer()
            Button("Save review", action: s.save).keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent).foregroundStyle(.black)
                .disabled(s.decisionNeedsReview)
        }
    }
}
