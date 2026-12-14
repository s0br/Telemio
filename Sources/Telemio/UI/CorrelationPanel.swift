import SwiftUI
import UniformTypeIdentifiers

struct CorrelationPanel: View {
    let lines: [TranscriptLine]
    let events: [MotionEvent]
    let voice: [VoicePoint]
    let microphone: [VoicePoint]
    let audioTrack: Int
    let roles: SearchRoles
    let transcriptRevision: UUID
    @Binding var marks: [MomentMark]
    let milestones: [Milestone]
    let time: Double
    let live: Bool
    let onSeek: (Double) -> Void
    var reactions: [SearchReaction] = []

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var window = 4.0
    @State private var pitch = 15.0
    @State private var level = 8.0
    @State private var pause = 0.7
    @State private var direction = CorrelationQuery.Direction.around
    @State private var role: SearchRole?
    @State private var audio: SearchAudio?
    @State private var indexed: (Input, CorrelationEngine)?
    @State private var selection: Set<String>?
    @State private var limit = 50
    @State private var rows: [CorrelationEngine.Match] = []
    @State private var totals: [Set<String>: Int] = [:]
    @State private var applied = CorrelationQuery()
    @State private var message = ""
    @State private var working = true
    @State private var writing = false

    // Refresh live on the recording clock instead of reindexing at display rate.
    private struct Input: Equatable {
        let time: Double
        let audioCount, micCount, motionCount, track: Int
        let transcript: UUID?
        let roles: SearchRoles
        let markers: [Milestone]
        let reactions: [SearchReaction]
    }
    private struct Revision: Equatable {
        let input: Input
        let query: SearchPreset
        let selection: Set<String>?
    }

    @State private var presetID = UUID()

    private var revision: Revision {
        let input = Input(time: live ? floor(time / 2) : time, audioCount: live ? 0 : voice.count,
                          micCount: live ? 0 : microphone.count, motionCount: live ? 0 : events.count,
                          track: audioTrack, transcript: live ? nil : transcriptRevision,
                          roles: roles, markers: live ? [] : milestones, reactions: reactions)
        let query = SearchPreset(id: presetID, text: search, window: window, pitch: pitch, level: level,
                                 quiet: pause, direction: direction, role: role, audio: audio)
        return Revision(input: input, query: query, selection: selection)
    }

    private func restore(_ preset: SearchPreset) {
        search = preset.text
        window = preset.window
        pitch = preset.pitch
        level = preset.level
        pause = preset.quiet
        direction = preset.direction
        role = preset.role
        audio = preset.audio
        selection = nil
        limit = 50
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("Sequences", systemImage: "waveform.path.ecg")
                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(HUDStyle.aqua)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(HUDStyle.secondary)
                    TextField("Try “budget” + face, or pause > 2s then higher pitch", text: $search)
                        .textFieldStyle(.plain).accessibilityIdentifier("sequences.query")
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help("Clear query")
                    }
                }.padding(9).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 7))
                SavedSearchMenu(current: revision.query, restore: restore, message: $message)
                Menu("Export") {
                    if applied.reactionLabels.isEmpty {
                        Button("JSON report") { export(json: true) }
                        Button("CSV measurements") { export(json: false) }
                    } else {
                        Button("JSON including reviewed reactions…") { export(json: true, includeReactions: true) }
                        Button("CSV including reviewed reactions…") { export(json: false, includeReactions: true) }
                    }
                }.fixedSize().disabled(working || writing || rows.isEmpty)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            HStack(spacing: 0) {
                filters.frame(width: 258)
                Divider()
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("\(rows.count) matches").font(.headline.monospacedDigit())
                            if working || writing { ProgressView().controlSize(.small) }
                            Spacer()
                            if selection != nil {
                                Button("Show all patterns") { selection = nil }.controlSize(.small)
                            }
                            Text(live ? "Live review" : "Click a time for a 1 s lead-in")
                                .font(.caption).foregroundStyle(HUDStyle.secondary)
                        }
                        Text(applied.explanation).font(.callout).foregroundStyle(HUDStyle.aqua)
                            .lineLimit(2).padding(.top, 4)
                        if !message.isEmpty {
                            Text(message).font(.caption).foregroundStyle(HUDStyle.gold).lineLimit(2)
                        }
                    }.padding(16).background(.black.opacity(0.13))
                    Divider()
                    matches
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                Text("Tracks and speakers are independent. Timing alone cannot establish intent, agreement or cause.")
                Spacer()
                Text("Local search").foregroundStyle(HUDStyle.aqua)
            }.font(.caption).foregroundStyle(HUDStyle.secondary).padding(12)
        }
        .frame(width: 918, height: 584)
        .background(HUDStyle.panel).preferredColorScheme(.dark).tint(HUDStyle.aqua)
        .onChange(of: search) { selection = nil; limit = 50 }
        .onChange(of: role) { selection = nil }
        .onChange(of: audio) { selection = nil }
        .onChange(of: direction) { selection = nil }
        .onChange(of: [window, pitch, level, pause]) { selection = nil }
        .task(id: revision) { await update() }
    }

    private var filters: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Context").font(.headline)
                Picker("Time relative to first cue", selection: $direction) {
                    ForEach(CorrelationQuery.Direction.allCases, id: \.self) { side in
                        Text(side.rawValue).tag(side)
                    }
                }.pickerStyle(.segmented).labelsHidden()
                options("Window", value: $window, choices: [1, 2, 4, 8, 15, 30], unit: " s")
                options("Pitch change", value: $pitch, choices: [5, 10, 15, 20, 30, 40], unit: "%")
                options("Level change", value: $level, choices: [3, 5, 8, 10, 15], unit: " dB")
                options("Quiet or gap", value: $pause, choices: [0.2, 0.5, 0.7, 1, 2, 3, 5], unit: " s")
                Picker("Caption role", selection: $role) {
                    Text("All labels").tag(nil as SearchRole?)
                    ForEach(SearchRole.allCases, id: \.self) { role in
                        Text(role.rawValue.capitalized).tag(Optional(role))
                    }
                }
                Picker("Audio", selection: $audio) {
                    Text("Any input").tag(nil as SearchAudio?)
                    ForEach(SearchAudio.allCases, id: \.self) { source in
                        Text(source.label).tag(Optional(source))
                    }
                }
                Divider()
                Text("Search examples").font(.headline)
                ForEach(["goal + pitch", "pause > 2s + posture + pitch", "blink then higher pitch", "“budget” + face", "blink during “budget”",
                         "goal + pitch from 0:10 to 1:20", "role:buyer “pilot” + blink track 2",
                         "frustrated then interested topic:setup within 20s",
                         "reaction:curious evidence:reviewer", "bored during blink"], id: \.self) { example in
                    Button(example) { search = example }
                        .buttonStyle(.plain).foregroundStyle(HUDStyle.aqua)
                }
                Divider()
                Group {
                    Text("Query terms override controls. “Then” orders onsets. “During” requires overlapping intervals. Put spoken words in quotes.")
                    Text("Pitch and level compare 300 ms with up to six earlier seconds on the same input. Speaker roles filter captions and reviews linked to those captions.")
                    Text("Only accepted reviews are searchable. Ordered reaction pairs require the same speaker, topic and track within 30 seconds. Use underscores for spaces in topics.")
                    Text("Pause means a measured quiet input at or below −46 dBFS. A gap is missing caption coverage.")
                    Text("Repeated patterns share the same cue types and audio directions. Each result shows up to 14 cues.")
                }.font(.caption).foregroundStyle(HUDStyle.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(16)
        }
    }

    private func options(_ name: String, value: Binding<Double>, choices: [Double], unit: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Picker(name, selection: value) {
                ForEach(choices, id: \.self) { choice in
                    Text(String(format: "%g", choice) + unit).tag(choice)
                }
            }.labelsHidden().frame(width: 90)
        }
    }

    private var matches: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows.prefix(limit)) { row in
                    HStack {
                        Button { jump(row.anchor) } label: {
                            Label(HUDTime.precise(row.anchor), systemImage: live ? "clock" : "play.circle.fill")
                                .font(.headline.monospacedDigit()).foregroundStyle(HUDStyle.aqua)
                        }.buttonStyle(.plain).disabled(live).accessibilityIdentifier("sequences.hit.\(row.id)")
                        Button {
                            marks.append(row.bookmark())
                            message = "Bookmark added. Save the review to keep it after closing."
                        } label: { Image(systemName: "bookmark") }
                        .buttonStyle(.plain).help("Bookmark this sequence at its exact onset")
                        .disabled(marks.contains { $0.time == row.anchor })
                        Spacer()
                        let repeated = totals[row.signature] ?? 1
                        if repeated > 1 && selection == nil {
                            Button("Same pattern ×\(repeated)") { selection = row.signature; limit = 50 }
                                .buttonStyle(.plain).font(.caption).foregroundStyle(HUDStyle.gold)
                        }
                    }.padding(.bottom, 7)
                    ForEach(row.cues.indices, id: \.self) { i in
                        cueRow(row.cues[i], anchor: row.anchor)
                    }
                    Divider().padding(.vertical, 12)
                }
                if rows.count > limit {
                    Button("Show more") { limit += 50 }.padding(.bottom, 14)
                }
            }.padding(16)
        }
        .overlay {
            if rows.isEmpty && !working {
                VStack(spacing: 9) {
                    Image(systemName: "waveform").font(.title2).foregroundStyle(HUDStyle.aqua)
                    Text("No matching sequences").font(.headline)
                    Text("Try a wider window or a single signal such as pitch. The default search needs two different sources.")
                        .foregroundStyle(HUDStyle.secondary).multilineTextAlignment(.center).frame(maxWidth: 350)
                }
            }
        }
        .background(.black.opacity(0.18))
    }

    private func cueRow(_ cue: CorrelationEngine.Cue, anchor: Double) -> some View {
        let tint = color(cue.kind)
        return Button { jump(cue.start) } label: {
            HStack(spacing: 10) {
                Text(HUDTime.precise(cue.start)).font(.caption.monospacedDigit())
                    .foregroundStyle(HUDStyle.secondary).frame(width: 86, alignment: .leading)
                Circle().fill(tint).frame(width: 5, height: 5)
                Text(cue.label).foregroundStyle(tint).lineLimit(1)
                if let role = cue.role { Text(role.rawValue).foregroundStyle(HUDStyle.secondary) }
                if cue.excerpt.isEmpty {
                    Text(cue.detail).monospacedDigit().lineLimit(1)
                } else {
                    Text(cue.excerpt).lineLimit(1).help(String(cue.excerpt.prefix(320)))
                }
                Spacer(minLength: 0)
                Text(String(format: "%+.2f s", cue.start - anchor)).font(.caption.monospacedDigit())
                    .foregroundStyle(HUDStyle.secondary)
            }
            .font(.callout).padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(live)
    }

    private func color(_ kind: CorrelationEngine.Kind) -> Color {
        switch kind {
        case .goal: HUDStyle.mint
        case .motion, .posture: HUDStyle.gold
        case .gap, .caption: HUDStyle.secondary
        default: HUDStyle.aqua
        }
    }

    private func jump(_ when: Double) {
        guard !live, let target = HUDTime.replayTarget(when, duration: time, within: applied.interval) else { return }
        onSeek(target)
        dismiss()
    }

    @MainActor private func update() async {
        working = true
        try? await Task.sleep(for: .milliseconds(140))
        guard !Task.isCancelled else { return }
        let revision = revision, lines = lines, events = events, voice = voice, markers = milestones
        let time = time, live = live, microphone = microphone
        let cached = indexed?.0 == revision.input ? indexed?.1 : nil
        let task = Task.detached(priority: .userInitiated) {
            let query = revision.query.query
            let index = cached ?? CorrelationEngine(lines: lines, events: events, voice: voice, milestones: markers,
                through: time, live: live, microphone: microphone, recordingTrack: revision.input.track,
                roles: revision.input.roles, duration: live ? .infinity : time, reactions: revision.input.reactions)
            var rows = index.search(query)
            var totals: [Set<String>: Int] = [:]
            for row in rows { totals[row.signature, default: 0] += 1 }
            if let signature = revision.selection { rows.removeAll { $0.signature != signature } }
            return (query, rows, totals, index)
        }
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        guard !Task.isCancelled else { return }
        indexed = (revision.input, result.3)
        message = result.3.unavailable(for: result.0) ?? ""
        applied = result.0
        rows = result.1
        totals = result.2
        working = false
    }

    @MainActor private func export(json: Bool, includeReactions: Bool = false) {
        let panel = NSSavePanel()
        let ext = json ? "json" : "csv"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = "Telemio-Sequences." + ext
        panel.message = includeReactions
            ? "Include reviewed labels, evidence type, times and matching measurements. Topics, transcript text, media and names stay private."
            : "Save matching measurements, goal labels, track numbers and times in plain text. No media, transcript text or speaker names are included."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let report = CorrelationReport(rows, query: applied, includeReactions: includeReactions)
        writing = true
        message = ""
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    let data = try json ? report.json() : report.csv()
                    try data.write(to: url, options: .atomic)
                }.value
                message = "Saved \(report.matches.count) matches to \(url.lastPathComponent)"
            } catch { message = error.localizedDescription }
            writing = false
        }
    }
}
