import SwiftUI

struct VoiceLab: View {
    @ObservedObject var s: Session
    let sourceLabel: String
    let lines: [TranscriptLine]
    let trace: VoiceTrace
    let time: Double
    let canSeek: Bool
    let onSeek: (Double) -> Void
    let onApply: ([TranscriptLine]) -> Void

    private enum Tab: String, CaseIterable {
        case groups = "Voice groups", links = "Speaker links", speakers = "Delivery", changes = "Changes"
    }

    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.groups
    @State private var report = AcousticReport()
    @State private var analyzed: [TranscriptLine] = []
    @State private var names: [Int: String] = [:]
    @State private var proposal: SpeakerLabelReview?
    @State private var revision = 0
    @State private var linkReview = SpeakerLinker.Review()
    @State private var loading = true
    @State private var lastSample: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("Voice analysis", systemImage: "waveform").font(.title2.weight(.semibold))
                Text("ON DEVICE").font(.caption2.bold()).foregroundStyle(HUDStyle.aqua)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Refresh") { revision += 1 }.disabled(loading || proposal != nil)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 18) {
                metric("Pitch", report.pitchMedian, "%.0f Hz")
                metric("Level", report.levelMedian, "%.1f dBFS")
                metric("Jitter", report.jitterPercent, "%.2f%%")
                metric("Shimmer", report.shimmerPercent, "%.2f%%")
                metric("Harmonicity", report.harmonicityDB, "%.1f dB")
            }
            Text("\(sourceLabel) · \(report.qualitySummary)")
                .foregroundStyle(HUDStyle.secondary).font(.caption)
            Divider()
            if let revised = proposal {
                preview(revised)
            } else {
                Picker("Perspective", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { t in Text(t.rawValue).tag(t) }
                }.labelsHidden().pickerStyle(.segmented)
                switch tab {
                case .groups: voiceGroups
                case .links:
                    if !canSeek {
                        empty("Timing suggestions are for recordings. For live review, select a face at the end of a caption to link that turn manually.")
                    } else if lines.isEmpty {
                        empty("Import a transcript or transcribe this recording to link individual turns.")
                    } else {
                        SpeakerLinkPanel(s: s, revision: revision, review: $linkReview, replay: seek)
                    }
                case .speakers: delivery
                case .changes: changes
                }
            }
            Divider()
            HStack {
                Text("Analyzed through " + (lastSample.map(HUDTime.clock) ?? "—")).monospacedDigit()
                Spacer()
                if trace.points.last?.time != lastSample || (canSeek && analyzed != lines) {
                    Text("New data available. Refresh for the latest results.").foregroundStyle(HUDStyle.gold)
                } else {
                    Text("Audio can include multiple voices, music or noise.")
                }
            }.font(.caption).foregroundStyle(HUDStyle.secondary)
        }
        .padding(21).frame(width: 780, height: 590).background(HUDStyle.panel)
        .tint(HUDStyle.aqua).preferredColorScheme(.dark)
        .task(id: revision) {
            loading = true
            names.removeAll()
            let points = trace.points, cues = canSeek ? lines : [], limit = time
            let computation = Task.detached(priority: .userInitiated) {
                AcousticReport.build(points: points, lines: cues, through: limit)
            }
            let value = await withTaskCancellationHandler(operation: { await computation.value },
                                                          onCancel: { computation.cancel() })
            guard !Task.isCancelled else { return }
            report = value
            analyzed = cues
            lastSample = points.last(where: { $0.time <= limit })?.time
            loading = false
        }
    }

    private func metric(_ name: String, _ value: Double?, _ format: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.caption.weight(.medium)).foregroundStyle(HUDStyle.secondary)
            Text(value.map { String(format: format, $0) } ?? "—")
                .font(.system(size: 17, weight: .medium, design: .monospaced)).foregroundStyle(HUDStyle.aqua)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func seek(_ start: Double) {
        guard canSeek else { return }
        onSeek(max(0, start - 0.7))
        dismiss()
    }

    private var voiceGroups: some View {
        let groups = Set(report.turns.compactMap(\.cluster)).sorted()
        let eligible = canSeek && analyzed.contains { $0.speaker.isEmpty }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Experimental groups use similar sound spectra and pitch. One voice may split or several may merge. Listen before assigning names. A group has no link to a face.")
                .font(.callout).foregroundStyle(HUDStyle.secondary)
            if eligible && !groups.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 18) {
                        ForEach(groups, id: \.self) { k in
                            HStack(spacing: 6) {
                                Text("G\(k)").foregroundStyle(HUDStyle.aqua).bold()
                                TextField("Speaker name", text: Binding(
                                    get: { names[k] ?? "" },
                                    set: { names[k] = String($0.prefix(80)) }
                                )).frame(width: 136)
                            }
                        }
                    }.padding(.bottom, 5)
                }
                HStack {
                    Text("Only unlabelled lines with clear, single-group coverage can change.")
                    Spacer()
                    Button("Preview labels") {
                        proposal = SpeakerLabelReview(lines: analyzed, turns: report.turns, names: names)
                    }.disabled(loading || analyzed != lines || !names.values.contains { !$0.isEmpty })
                }.font(.caption)
            }
            if report.turns.isEmpty {
                empty("Groups need sustained, unclipped audio with a measurable pitch and several frequency bands.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(report.turns.indices, id: \.self) { i in
                            let turn = report.turns[i]
                            Button { seek(turn.start) } label: {
                                HStack(spacing: 20) {
                                    Text(HUDTime.precise(turn.start) + "  –  " + HUDTime.precise(turn.end)).monospacedDigit()
                                    Text(turn.cluster.map { "Group \($0)" } ?? "Unassigned")
                                        .foregroundStyle(turn.cluster == nil ? HUDStyle.secondary : HUDStyle.aqua)
                                    Spacer()
                                    Text((turn.confidence ?? 0) >= 0.43 ? "Clear match" : "Review")
                                    if canSeek { Image(systemName: "play.fill") }
                                }.padding(.vertical, 9).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(!canSeek)
                            Divider()
                        }
                    }
                }
            }
        }.frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func preview(_ review: SpeakerLabelReview) -> some View {
        HStack {
            Text("\(review.accepted.count) of \(review.indexes.count) accepted").font(.headline)
            Spacer()
            Button("Undo") { proposal?.undo() }.disabled(!review.canUndo)
                .keyboardShortcut("z", modifiers: .command)
            Button("Back") { proposal = nil }
            Button("Confirm accepted labels") {
                guard let edits = review.confirmed(ifUnchanged: lines) else { return }
                onApply(edits)
                dismiss()
            }.buttonStyle(.borderedProminent).disabled(review.accepted.isEmpty || review.original != lines)
        }
        if review.indexes.isEmpty {
            empty("No eligible captions. Check the names, group quality and caption timing.")
        } else {
            Text("Skipped and rejected lines stay unassigned. Confirmed names still need a separate role under Goal.")
                .font(.caption).foregroundStyle(HUDStyle.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(review.indexes, id: \.self) { i in
                        let cue = review.suggestions[i]
                        let choice = review.choice(i)
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(HUDTime.precise(cue.start)).monospacedDigit()
                            VStack(alignment: .leading) {
                                Text(verbatim: cue.speaker).bold().foregroundStyle(HUDStyle.aqua)
                                Text(verbatim: cue.text)
                            }
                            Spacer()
                            Button(choice == .accepted ? "Accepted" : "Accept") {
                                proposal?.choose(.accepted, at: i)
                            }.disabled(choice == .accepted)
                            Button(choice == .rejected ? "Rejected" : "Reject") {
                                proposal?.choose(.rejected, at: i)
                            }.disabled(choice == .rejected)
                        }
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var delivery: some View {
        if report.speakers.isEmpty {
            empty(canSeek ? "Add speaker labels to compare delivery." : "Delivery uses speaker-labelled recording captions. Live quotes have no measured duration.")
        } else {
            if report.overlappingWindows > 0 {
                Text("\(report.overlappingWindows) windows overlap multiple captions. Excluded from per-speaker audio.")
                    .font(.caption).foregroundStyle(HUDStyle.gold)
            }
            Text("Caption timing estimates speaking rate, handoff delays and changes from the first to the last half. Pitch and level use mix windows inside one label only. Word cues use English.")
                .font(.callout).foregroundStyle(HUDStyle.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(report.speakers, id: \.label) { s in
                        HStack {
                            Text(s.label).font(.headline).lineLimit(1)
                            Spacer()
                            Text("\(s.words) words  ·  \(s.fillers) fillers  ·  \(s.repetitions) repeats  ·  \(s.restarts) repair phrases").font(.caption)
                        }
                        Text("\(s.exclusiveWindows) single-caption windows" +
                             (s.hasCaptionOverlap ? " · Pace includes overlapping caption time" : ""))
                            .font(.caption).foregroundStyle(HUDStyle.secondary)
                        HStack {
                            metric("Words/min", s.wordsPerMinute, "%.0f")
                            metric("Δ words/min", s.rateChangeWPM, "%+.0f")
                            metric("Handoff", s.responseDelay, "%.2f s")
                            metric("Pitch", s.pitchHz, "%.0f Hz")
                            metric("Pitch SD", s.pitchSD, "%.1f Hz")
                            metric("Level", s.levelDB, "%.1f dB")
                        }
                        Divider()
                    }
                }.padding(.trailing, 8)
            }
        }
    }

    @ViewBuilder private var changes: some View {
        Text("A 300 ms pitch or level shift compares with up to 30 prior pitched windows. Caption gaps and overlaps describe transcript timing. Select a time to hear the lead-in.")
            .font(.callout).foregroundStyle(HUDStyle.secondary)
        if report.moments.isEmpty { empty("No qualifying changes detected yet.") }
        else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(report.moments.indices, id: \.self) { i in
                        let item = report.moments[i]
                        Button { seek(item.time) } label: {
                            HStack(spacing: 18) {
                                Text(HUDTime.precise(item.time)).monospacedDigit().foregroundStyle(HUDStyle.aqua)
                                Text(item.detail)
                                Spacer()
                                if canSeek { Image(systemName: "play.fill") }
                            }.padding(.vertical, 9).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(!canSeek)
                        Divider()
                    }
                }
            }
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text).foregroundStyle(HUDStyle.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
