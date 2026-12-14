import SwiftUI

struct TranscriptEditor: View {
    @ObservedObject var s: Session
    @State private var revision: UUID?
    @State private var selected = Set<Int>()
    @State private var speaker = ""
    @State private var editing: Int?
    @State private var start = ""
    @State private var end = ""
    @State private var words = ""
    @State private var split = false
    @State private var boundary = ""
    @State private var second = ""
    @State private var preview: TranscriptPreview?
    @State private var role: MeetingRole?
    @State private var groups: TranscriptGroups?
    @State private var refresh = UUID()
    @State private var grouping = false
    @State private var reviewIndices: [Int]?
    private struct ReviewSource: Equatable {
        let revision: UUID
        let request: UUID
    }

    private var validGroups: TranscriptGroups? {
        guard groups?.revision == s.transcriptRevision else { return nil }
        return groups
    }

    private var displayed: [Int] {
        guard revision == s.transcriptRevision, let reviewIndices else { return Array(s.lines.indices) }
        return reviewIndices.filter { s.lines.indices.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if s.transcriptPending {
                HStack {
                    ProgressView(s.transcribing ? "Transcribing on this Mac…" : "Finishing transcription…")
                    Spacer()
                    if s.transcribing { Button("Cancel", action: s.cancelTranscription) }
                }
            } else if s.lines.isEmpty, s.mode == .recording {
                onboarding
            } else if let preview {
                Text("Export preview · \(preview.count) captions").font(.headline)
                Text("This plain-text file includes timestamps, names and spoken words.").font(.callout)
                ScrollView {
                    Text(String(decoding: preview.data, as: UTF8.self))
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 128, idealHeight: 268, maxHeight: 330)
                HStack {
                    Button("Back") { self.preview = nil }.accessibilityIdentifier("transcript.back")
                    Spacer()
                    Button("Export JSON…") { s.exportTranscript(preview) }
                }
            } else {
                if let editing, s.lines.indices.contains(editing) {
                    editor(editing)
                } else if s.canEditTranscript {
                    commands
                }
                list
            }
        }
        .onAppear { revision = s.transcriptRevision }
        .task(id: ReviewSource(revision: s.transcriptRevision, request: refresh)) {
            await loadGroups()
        }
        .onChange(of: s.transcriptRevision) { _, value in
            reset()
            revision = value
        }
    }

    private var onboarding: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Start with the words", systemImage: "captions.bubble").font(.headline)
            Text("Draft timed captions from the selected audio track in your Mac’s current language. Speech Recognition access is required. No recording is sent to a cloud service.")
            HStack {
                Button("Transcribe on Mac", action: s.transcribe)
                    .buttonStyle(.borderedProminent).disabled(s.audioTrackCount == 0 || s.duration <= 0)
                    .accessibilityIdentifier("transcript.transcribe")
                Button("Open timed captions…") { s.captions(openSetup: false) }
                    .accessibilityIdentifier("transcript.import")
            }
            if s.audioTrackCount == 0 {
                Text("No usable audio track yet. You can import SRT, WebVTT or timed JSON.")
                    .foregroundStyle(HUDStyle.gold)
            }
            Divider()
            Text("Next, check the words and select similar voices together. Assign speaker names and roles only after you have listened. A role applies to every turn with that name.")
                .font(.callout).foregroundStyle(HUDStyle.secondary)
        }.fixedSize(horizontal: false, vertical: true)
    }

    @MainActor private func loadGroups() async {
        groups = nil
        grouping = false
        guard s.mode == .recording, !s.lines.isEmpty, s.lines.contains(where: { $0.speaker.isEmpty }) else { return }
        let lines = s.lines, points = s.voice.points, stamp = s.transcriptRevision
        grouping = true
        let worker = Task.detached(priority: .utility) {
            TranscriptGroups(lines: lines, turns: AcousticTurns.analyze(points), revision: stamp, samples: points.count)
        }
        let value = await withTaskCancellationHandler(operation: { await worker.value },
                                                      onCancel: { worker.cancel() })
        guard !Task.isCancelled, stamp == s.transcriptRevision else { return }
        grouping = false
        groups = value
    }

    private func select(_ indices: [Int], name: String = "") {
        guard revision == s.transcriptRevision else { return }
        selected = Set(indices)
        reviewIndices = indices
        speaker = name
        role = nil
    }

    private func assign(_ name: String, role: MeetingRole?) {
        guard let revision else { return }
        if s.assignTranscriptBatch(selected, name: name, role: role, revision: revision) { reset() }
    }

    private var commands: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Menu("Select turns") {
                    Button("Unassigned") { select(s.lines.indices.filter { s.lines[$0].speaker.isEmpty }) }
                    ForEach(s.speakers, id: \.self) { name in
                        Button(name) { select(s.lines.indices.filter { s.lines[$0].speaker == name }, name: name) }
                    }
                }.fixedSize().accessibilityIdentifier("transcript.select")
                if !selected.isEmpty || reviewIndices != nil {
                    Button("Show all") { reset() }
                }
                Spacer()
                Button("Undo", action: s.undoTranscriptEdit).accessibilityIdentifier("transcript.undo").disabled(!s.canUndoTranscript)
                    .keyboardShortcut("z", modifiers: .command)
                if s.mode == .recording {
                    Button("Fill gaps") { s.runTranscription(fillGaps: true) }
                        .disabled(s.audioTrackCount == 0 || s.duration <= 0)
                        .help("Run speech recognition again on this Mac. Only uncovered intervals can change.")
                        .accessibilityIdentifier("transcript.fillGaps")
                }
                Button("Preview export") { preview = s.previewTranscript() }.accessibilityIdentifier("transcript.preview").disabled(s.lines.isEmpty)
            }
            if selected.isEmpty && reviewIndices == nil {
                recommendations
            } else {
                batchControls
            }
        }
    }

    @ViewBuilder private var recommendations: some View {
        if grouping {
            ProgressView("Grouping voices on this Mac…").controlSize(.small)
        } else if let groups = validGroups {
            HStack(spacing: 8) {
                if !groups.indices.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(groups.indices.keys.sorted(), id: \.self) { number in
                                let indices = groups.indices[number] ?? []
                                Button("Group \(number) · \(indices.count)") { select(indices) }
                                    .deskControl("transcript.group.\(number)", "Review voice group \(number), \(indices.count) captions")
                            }
                        }
                    }
                } else {
                    Text("No clear voice groups. Select turns manually.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                Button(groups.samples == s.voice.points.count ? "Refresh" : "Update groups") { refresh = UUID() }
                    .accessibilityIdentifier("transcript.refresh")
            }
            Text("Similar voices are suggestions. Listen before assigning. Named turns stay unchanged when groups refresh.")
                .font(.caption).foregroundStyle(HUDStyle.secondary)
        } else {
            Text("Select turns by name or check individual rows. Export to keep your edits.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var batchControls: some View {
        HStack(spacing: 7) {
            TextField("Speaker name", text: $speaker).accessibilityIdentifier("transcript.name")
            if s.goalsEnabled {
                Picker("Role", selection: $role) {
                    Text("Keep role").tag(nil as MeetingRole?)
                    ForEach(MeetingRole.allCases) { item in Text(item.rawValue).tag(Optional(item)) }
                }.labelsHidden().frame(width: 112).accessibilityIdentifier("transcript.role")
            }
            Button("Apply to \(selected.count)") { assign(speaker, role: s.goalsEnabled ? role : nil) }
                .disabled(selected.isEmpty || speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("transcript.assign")
            Button("Unassign") { assign("", role: nil) }.disabled(selected.isEmpty)
        }
        Text("Check the selected turns. Changing a role affects all captions with that name.")
            .font(.caption).foregroundStyle(HUDStyle.gold)
    }

    private func editor(_ i: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if split {
                Text("Check both captions and enter the split time in seconds.").font(.callout)
                TextField("First caption", text: $words, axis: .vertical).lineLimit(1...2)
                HStack {
                    Text(start + " s")
                    TextField("Split at", text: $boundary)
                    Text(end + " s")
                }
                TextField("Second caption", text: $second, axis: .vertical).lineLimit(1...2)
            } else {
                HStack {
                    Text("Start (s)")
                    TextField("Start", text: $start)
                    Text("End (s)")
                    TextField("End", text: $end)
                }
                TextField("Speaker name (optional)", text: $speaker)
                TextField("Caption", text: $words, axis: .vertical).lineLimit(1...4)
            }
            HStack {
                Button("Cancel") { reset() }
                Spacer()
                Button(split ? "Apply split" : "Apply correction") {
                    if split {
                        apply(.split(i, at: Double(boundary) ?? .nan, first: words, second: second))
                    } else {
                        apply(.replace(i, .init(start: Double(start) ?? .nan, end: Double(end) ?? .nan,
                                                speaker: speaker, text: words)))
                    }
                }
            }
        }
    }

    private var list: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(displayed, id: \.self) { i in
                        row(i, s.lines[i]).id(i)
                    }
                }
            }
            .frame(minHeight: 112, idealHeight: editing == nil ? 310 : 250, maxHeight: .infinity)
            .onAppear {
                if let i = s.lines.lastIndex(where: { $0.start <= s.time }) {
                    reader.scrollTo(i, anchor: .center)
                }
            }
        }
    }

    private func row(_ i: Int, _ line: TranscriptLine) -> some View {
        HStack(alignment: .top) {
            if s.canEditTranscript && editing == nil {
                Toggle("Select turn \(i + 1)", isOn: Binding(get: { selected.contains(i) }, set: { on in
                    if on { selected.insert(i) } else { selected.remove(i) }
                })).toggleStyle(.checkbox).labelsHidden().accessibilityIdentifier("transcript.turn.\(i)")
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(HUDTime.precise(line.start) + " – " + HUDTime.precise(line.end))
                        .font(.caption.monospacedDigit()).foregroundStyle(HUDStyle.aqua)
                    Text(line.speaker.isEmpty ? "Unassigned" : line.speaker).fontWeight(.medium).lineLimit(1)
                    if let badge = validGroups?.badges[i] {
                        Text("Group \(badge)").font(.caption).foregroundStyle(HUDStyle.secondary)
                    } else if s.goalsEnabled && !line.speaker.isEmpty {
                        Text(s.role(of: line.speaker).rawValue).font(.caption).foregroundStyle(HUDStyle.secondary)
                    }
                }
                Text(line.text).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if s.mode == .recording, editing == nil {
                Button { s.pause(); s.seek(line.start); s.dismiss() } label: { Image(systemName: "play.fill") }
                    .help("Replay from this caption").accessibilityLabel("Replay turn \(i + 1)")
            }
            if s.canEditTranscript, editing == nil, selected.isEmpty, reviewIndices == nil {
                Menu {
                    Button("Edit words, speaker or times") { edit(i, line, splitting: false) }
                    Button("Split caption") { edit(i, line, splitting: true) }
                    Button("Merge with next caption") { apply(.mergeWithNext(i)) }
                        .disabled(i + 1 >= s.lines.count || s.lines[i + 1].speaker != line.speaker)
                } label: { Image(systemName: "ellipsis.circle") }.fixedSize().accessibilityLabel("Edit turn \(i + 1)")
            }
        }
        .padding(8)
        .background(editing == i || selected.contains(i) || s.caption == line ? HUDStyle.aqua.opacity(0.09) : Color.clear)
    }

    private func edit(_ index: Int, _ line: TranscriptLine, splitting: Bool) {
        editing = index
        split = splitting
        start = String(line.start)
        end = String(line.end)
        speaker = line.speaker
        if splitting {
            let parts = line.text.split(whereSeparator: \.isWhitespace)
            let cut = max(1, parts.count / 2)
            words = parts.prefix(cut).joined(separator: " ")
            second = parts.dropFirst(cut).joined(separator: " ")
            boundary = String(line.start + (line.end - line.start) / 2)
        } else { words = line.text }
    }

    private func apply(_ operation: TranscriptCorrection) {
        guard let revision else { return }
        if s.correctTranscript(operation, revision: revision) { reset() }
    }

    private func reset() {
        selected = []
        reviewIndices = nil
        speaker = ""
        role = nil
        editing = nil
        preview = nil
        split = false
        words = ""
        second = ""
    }
}
