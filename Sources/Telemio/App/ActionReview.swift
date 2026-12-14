import SwiftUI
import UniformTypeIdentifiers

/// A relative phrase stays literal unless a person supplies a calendar date and meeting zone.
struct CalendarDeadlineFields: View {
    @Binding var item: SalesCommitment
    @State private var date = Date()
    @State private var zone = TimeZone.current.identifier

    private var summary: String {
        guard let value = item.calendarDeadline else { return "Literal deadline only" }
        guard !value.ambiguous, let moment = value.instant, let timeZone = TimeZone(identifier: value.timeZoneID)
        else { return "Ambiguous · " + value.timeZoneID }
        let format = DateFormatter()
        format.timeZone = timeZone
        format.dateStyle = .medium
        format.timeStyle = .short
        return format.string(from: moment) + " · " + value.timeZoneID
    }

    var body: some View {
        DisclosureGroup(summary) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Meeting time zone", selection: $zone) {
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { identifier in
                        Text(identifier).tag(identifier)
                    }
                }
                DatePicker("Date and time", selection: $date, displayedComponents: [.date, .hourAndMinute])
                    .environment(\.timeZone, TimeZone(identifier: zone) ?? .current)
                HStack {
                    Button("Use date") { set(.init(instant: date, timeZoneID: zone, ambiguous: false)) }
                    Button("Mark ambiguous") { set(.init(instant: nil, timeZoneID: zone, ambiguous: true)) }
                    Button("Clear") { set(nil) }.disabled(item.calendarDeadline == nil)
                }
            }
        }
        .font(.callout)
        .onAppear {
            if let saved = item.calendarDeadline {
                zone = saved.timeZoneID
                if let instant = saved.instant { date = instant }
            }
        }
    }

    private func set(_ value: SalesCalendarDeadline?) {
        item.calendarDeadline = value
        item.verified = false
    }
}

struct ActionReview: View {
    @ObservedObject var s: Session
    private var remaining: [SalesCommitment] {
        let attached = Set(([s.decision] + s.additionalDecisions.map(\.item)).compactMap { $0.anchorKey })
        return s.reviewedSnapshot.actions.filter { item in
            guard let anchor = item.anchorKey else { return false }
            return !attached.contains(anchor)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let rule = s.criterion {
                Text("Matching turns · \(rule.phrase)").font(.headline)
                ForEach(s.reviewedSnapshot.criterionEvidence, id: \.self) { anchor in
                    if let line = anchor.resolve(in: s.lines) {
                        HStack {
                            if s.mode == .recording {
                                Button(HUDTime.precise(anchor.start)) { s.seekEvidence(anchor.start) }.buttonStyle(.link)
                            }
                            Text(line.speaker + "  " + line.text).lineLimit(2)
                            if !s.decision.evidence.contains(anchor) {
                                Button("Attach") {
                                    s.decision.evidence.append(anchor)
                                    s.decision.verified = false
                                }
                            }
                        }.font(.callout)
                    }
                }
            }
            ForEach(s.reviewedSnapshot.flags, id: \.self) { flag in
                Text(flag).foregroundStyle(HUDStyle.gold).font(.callout)
            }
            HStack {
                Text("Other actions").font(.headline)
                Spacer()
                Button("Add manually") { s.addDecision() }
            }
            ForEach(remaining.indices, id: \.self) { i in
                let item = remaining[i]
                HStack {
                    Text(item.action).bold()
                    Text([item.stage.rawValue, item.owner, item.deadline].filter { !$0.isEmpty }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Review") { s.addDecision(item) }
                }.font(.callout)
            }
            ForEach(s.additionalDecisions) { draft in
                Divider()
                CommitmentFields(item: Binding(get: {
                    s.additionalDecisions.first { $0.id == draft.id }?.item ?? draft.item
                }, set: { s.editDecision(draft.id, item: $0) }), lines: s.lines,
                changedTranscript: s.transcriptChanged && s.needsReview(draft),
                onSeek: s.mode == .recording ? { t in s.seekEvidence(t.start) } : nil)
                HStack {
                    if let line = s.caption, !draft.item.evidence.contains(SalesAnchor(line)) {
                        Button("Attach current caption") {
                            var item = draft.item
                            item.evidence.append(SalesAnchor(line))
                            item.verified = false
                            s.editDecision(draft.id, item: item)
                        }
                    }
                    Spacer()
                    Button("Remove from review") { s.removeDecision(draft.id) }
                }
                if s.needsReview(draft) {
                    Text("Enter the action and confirm its evidence, or remove it before saving.")
                        .font(.caption).foregroundStyle(HUDStyle.gold)
                    if draft.item.verified, !draft.item.action.isEmpty {
                        Button("Keep this action after review") { s.editDecision(draft.id, item: draft.item) }
                    }
                }
            }
        }
    }
}

/// Present the exact bytes before enabling the file picker. Saving a review
/// alone never exports a follow-up and changing a draft invalidates preview.
struct FollowUpExportPanel: View {
    @ObservedObject var s: Session
    @State private var expanded = false
    @State private var approval: Data?
    @State private var result = ""

    private var saved: Review? {
        guard s.mode == .recording, s.goalsEnabled, s.mediaStillMatches,
              !s.transcriptPending, !s.transcriptChanged, !s.evidenceTrackChanged,
              !s.decisionNeedsReview, !s.additionalNeedsReview, !s.removeSavedDecision,
              let review = s.activeReview, review.agreed == s.agreed,
              review.followUpStatus == s.followUp, review.salesOutcome == s.salesOutcome,
              review.goalFeedback == GoalCorrection.applicable(s.goalFeedback, to: review.milestones),
              review.otherSteps == s.additionalDecisions.map(\.item) else { return nil }
        if let item = review.commitment {
            guard s.decision == item else { return nil }
        } else if s.decision.verified { return nil }
        return review
    }

    var body: some View {
        DisclosureGroup("Export saved follow-ups", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Save your review first. The file includes accepted actions with an owner and deadline. Unresolved, duplicate and unverified steps stay out.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let review = saved {
                        let export = FollowUpExport(review: review, lines: s.lines)
                        Text("\(export.items.count) ready · \(export.excluded) excluded")
                        if !export.items.isEmpty, let data = try? export.json() {
                            Text(verbatim: String(decoding: data, as: UTF8.self))
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Toggle("I reviewed the actions and names in this plain-text file.", isOn: Binding(
                                get: { approval == data }, set: { approval = $0 ? data : nil }))
                                .toggleStyle(.checkbox)
                            Button("Save local JSON…") { write(data, reviewed: review) }
                                .disabled(approval != data)
                                .accessibilityIdentifier("goals.export.save")
                        }
                    } else {
                        Text("Save changes and check that the original recording, audio track and captions are attached.")
                            .foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
                    }
                    if !result.isEmpty { Text(result) }
                }.font(.callout).padding(.top, 6)
            }
        }.accessibilityIdentifier("goals.export")
    }

    private func write(_ data: Data, reviewed: Review) {
        guard approval == data else { return }
        defer { approval = nil }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Telemio-FollowUps.json"
        panel.message = "Choose a private local folder. The file includes the names and deadlines shown in your preview."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        s.reloadHistory()
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              !url.hasDirectoryPath, url.pathExtension.lowercased() == "json",
              let source = saved, source.id == reviewed.id, source.updatedAt == reviewed.updatedAt,
              (try? FollowUpExport(review: source, lines: s.lines).json()) == data else {
            result = "Check the destination and review the saved actions again."
            return
        }
        do {
            try PrivateArchive.write(data, to: url)
            result = "Saved \(url.lastPathComponent)."
        } catch {
            result = "Could not save. " + error.localizedDescription
        }
    }
}
