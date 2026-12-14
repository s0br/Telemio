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
    @State private var phrase = ""
    @State private var side = GoalCriterion.Side.buyer
    @State private var needsAction = false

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
            if let rule = GoalRule(rawValue: s.goal) {
                Text(rule.explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                TextField("Evidence phrase (optional)", text: $phrase)
                Picker("Spoken by", selection: $side) {
                    Text("Buyer").tag(GoalCriterion.Side.buyer)
                    Text("Seller").tag(GoalCriterion.Side.seller)
                }.pickerStyle(.segmented)
                Toggle("Require an accepted action in that turn", isOn: $needsAction)
                Text("Matches flag words for review. Leave blank to review the goal manually.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                Button("Done") {
                    if !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { setGoal() }
                    if GoalRule(rawValue: s.goal) == nil {
                        let rule = GoalCriterion(phrase: phrase, side: side, needsAction: needsAction)
                        s.criterion = rule.phrase.isEmpty ? nil : rule
                    }
                    s.showSetup = false
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 380)
        .onAppear {
            if let criterion = s.criterion {
                phrase = criterion.phrase
                side = criterion.side
                needsAction = criterion.needsAction
            }
        }
    }

    private func setGoal() {
        let text = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { s.goal = String(text.prefix(180)); custom = "" }
    }
}

struct CommitmentFields: View {
    @Binding var item: SalesCommitment
    let lines: [TranscriptLine]
    var changedTranscript = false
    var onSeek: ((SalesAnchor) -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Next step", systemImage: "calendar.badge.clock").font(.headline)
                Spacer()
                Picker("Status", selection: changed(\.stage)) {
                    ForEach(SalesStage.allCases) { stage in Text(stage.rawValue).tag(stage) }
                }.frame(maxWidth: 230)
            }
            if let missing = item.missingStep {
                Label(missing, systemImage: "questionmark.circle")
                    .font(.callout).foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
            }
            TextField("Action to take", text: changed(\.action))
            HStack {
                TextField("Owner", text: changed(\.owner))
                TextField("When", text: Binding(get: { item.deadline }, set: {
                    item.deadline = $0
                    item.calendarDeadline = nil
                    item.verified = false
                }))
            }
            CalendarDeadlineFields(item: $item)
            if let history = item.history, !history.isEmpty {
                Text(history.map { $0.kind.rawValue.capitalized }.joined(separator: " → "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(item.evidence.indices, id: \.self) { i in
                let anchor = item.evidence[i]
                let match = changedTranscript ? SalesAnchor.Match.stale : anchor.match(in: lines)
                HStack(alignment: .top) {
                    if let onSeek, case .found = match {
                        Button(HUDTime.precise(anchor.start)) { onSeek(anchor) }
                            .buttonStyle(.link).monospacedDigit()
                    } else {
                        Text(HUDTime.precise(anchor.start)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Group {
                        switch match {
                        case .found(let line): Text("\(line.speaker)  \(line.text)").foregroundStyle(.white)
                        case .ambiguous: Text("Duplicate caption. Check the original turn.")
                        case .unavailable: Text("Attach the original transcript to use this reference.")
                        case .stale: Text("Transcript changed. Check or replace this reference.")
                        }
                    }.lineLimit(3).frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(HUDStyle.gold)
                    Button {
                        item.verified = false
                        item.history?.removeAll { $0.turn == anchor }
                        item.evidence.remove(at: i)
                    } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).help("Detach this reference")
                }.font(.callout)
            }
            if let disputed = item.disputedTurns {
                ForEach(disputed, id: \.self) { turn in
                    HStack(alignment: .top) {
                        if !changedTranscript, let line = turn.resolve(in: lines) {
                            if let onSeek {
                                Button(HUDTime.precise(turn.start)) { onSeek(turn) }.buttonStyle(.link)
                            }
                            Text("Other reply · \(line.speaker)  \(line.text)").lineLimit(3)
                        } else {
                            Text("Other reply at \(HUDTime.precise(turn.start)) · Check the original transcript.")
                        }
                    }.font(.callout).foregroundStyle(HUDStyle.gold)
                }
            }
            Toggle("Evidence conflicts or remains unresolved", isOn: Binding(
                get: { item.conflictingEvidence == true },
                set: { item.conflictingEvidence = $0 ? true : nil; item.verified = false }
            ))
            if item.conflictingEvidence == true {
                Text("Save the disagreement for review. This meeting stays out of outcome comparisons.")
                    .font(.caption).foregroundStyle(HUDStyle.gold)
            }
            Toggle("I checked this next step. Save these details locally.", isOn: $item.verified)
                .toggleStyle(.checkbox)
                .disabled(item.action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func changed<V>(_ field: WritableKeyPath<SalesCommitment, V>) -> Binding<V> {
        Binding(get: { item[keyPath: field] }, set: { item[keyPath: field] = $0; item.verified = false })
    }
}

struct DealResult: View {
    @Binding var outcome: SalesOutcome
    @Binding var agreed: Bool?
    @Binding var followUp: SalesFollowUp
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Actual outcome").font(.headline)
            Picker("Actual outcome", selection: $outcome) {
                ForEach(SalesOutcome.allCases) { value in Text(value.rawValue).tag(value) }
            }.labelsHidden().pickerStyle(.segmented)
            Picker("Follow-up status", selection: $followUp) {
                ForEach(SalesFollowUp.allCases) { status in Text(status.rawValue).tag(status) }
            }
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
                if s.hasParticipantChanges {
                    Label(s.mode == .recording
                         ? "Saving includes reviewed reactions and speaker links on this Mac."
                         : "Live reactions are temporary and stay out of saved reviews.",
                          systemImage: "bookmark")
                        .font(.callout).foregroundStyle(HUDStyle.aqua)
                }
                if s.goalsEnabled {
                    Text(s.goal).font(.title3.weight(.semibold)).foregroundStyle(HUDStyle.aqua)
                    let current = s.reviewedSnapshot
                    Text((s.mode == .live ? "Confirmed lines" : "Entire recording") + "  ·  " + current.status)
                    if !current.prompt.isEmpty { Text(current.prompt).foregroundStyle(.secondary) }
                    GoalMarkerReview(s: s)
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
                        changedTranscript: !s.canShowSavedEvidence && s.decision.evidence == s.activeReview?.commitment?.evidence,
                        onSeek: s.mode == .recording ? { t in s.seekEvidence(t.start) } : nil)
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
                    ActionReview(s: s)
                    Divider()
                    DealResult(outcome: $s.salesOutcome, agreed: $s.agreed, followUp: $s.followUp)
                    if s.mode == .recording { FollowUpExportPanel(s: s) }
                }
                Text("Notes").font(.headline)
                TextEditor(text: $s.note).font(.body).frame(height: 84).border(.white.opacity(0.16))
                Text(s.goalsEnabled
                     ? "Saves notes, position, bookmarks, goal, outcome, review history, marker corrections and verified details on this Mac. No audio, video or automatic transcript excerpts."
                     : "Saves notes, position and bookmarks on this Mac. Existing sales details stay unchanged.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(.trailing, 8)
        }.frame(height: s.goalsEnabled ? 485 : 190)
        HStack {
            Spacer()
            if s.transcriptPending { Text("Waiting for transcription…").font(.caption) }
            Button("Save review", action: s.save).accessibilityIdentifier("goals.save").keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent).foregroundStyle(.black)
                .disabled(s.decisionNeedsReview || s.transcriptPending || s.additionalNeedsReview)
        }
    }
}

/// Corrections stay separate from automatic playback. A saved marker remains
/// reviewable without restoring speaker roles when its exact caption matches.
private struct GoalMarkerReview: View {
    @ObservedObject var s: Session
    @State private var expanded = false

    private var markers: [Milestone] {
        let snapshot = s.reviewedSnapshot
        if s.mode == .recording, !snapshot.hasCounterparty, snapshot.milestones.isEmpty,
           !s.transcriptChanged, let saved = s.activeReview { return saved.milestones }
        return snapshot.milestones
    }

    private func choice(_ key: GoalCorrection.Key) -> Binding<GoalCorrection.Choice> {
        Binding(get: { s.goalFeedback.last { $0.key == key }?.choice ?? .unreviewed }, set: { value in
            s.goalFeedback.removeAll { $0.key == key }
            if value != .unreviewed { s.goalFeedback.append(GoalCorrection(key: key, choice: value)) }
        })
    }

    var body: some View {
        let list = markers
        if !list.isEmpty {
            DisclosureGroup("Transcript evidence (\(list.count))", isExpanded: $expanded) {
                if expanded {
                    let keys = Dictionary(grouping: list.compactMap(GoalCorrection.Key.init), by: { $0 })
                    LazyVStack(alignment: .leading, spacing: 10) {
                        Text("Correct a marker for outcome comparisons. Disputed evidence excludes the meeting. Playback keeps the original cues.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        ForEach(list.indices, id: \.self) { i in
                            let marker = list[i]
                            if let key = GoalCorrection.Key(marker), keys[key]?.count == 1,
                               !s.evidenceTrackChanged, let line = key.turn.resolve(in: s.lines) {
                                HStack {
                                    if s.mode == .recording {
                                        Button(HUDTime.precise(key.turn.start)) { s.seekEvidence(key.turn.start) }
                                            .buttonStyle(.link).disabled(!s.canShowSavedEvidence)
                                            .help("Replay this turn")
                                    }
                                    Text(GoalTrail.compact(marker.label)).bold()
                                    Spacer()
                                    Picker("Review \(marker.label) at \(HUDTime.precise(marker.time))", selection: choice(key)) {
                                        ForEach(key.choices, id: \.self) { value in Text(value.rawValue).tag(value) }
                                    }.labelsHidden().frame(width: 150)
                                }
                                Text(line.speaker + "  " + line.text).lineLimit(3).help(line.text)
                            } else {
                                Text(HUDTime.precise(marker.time) + "  " + marker.label + " · Exact turn unavailable")
                                    .foregroundStyle(HUDStyle.gold)
                            }
                        }
                    }.font(.callout).padding(.top, 5)
                }
            }.accessibilityIdentifier("goals.evidence")
        }
    }
}
