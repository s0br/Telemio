import SwiftUI
import UniformTypeIdentifiers

struct CorrelationPanel: View {
    let lines: [TranscriptLine]
    let events: [MotionEvent]
    let voice: [VoicePoint]
    let milestones: [Milestone]
    let time: Double
    let live: Bool
    let onSeek: (Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var window = 4.0
    @State private var pitch = 15.0
    @State private var level = 8.0
    @State private var pause = 0.7
    @State private var direction = CorrelationQuery.Direction.around
    @State private var selection: Set<String>?
    @State private var limit = 50
    @State private var rows: [CorrelationEngine.Match] = []
    @State private var totals: [Set<String>: Int] = [:]
    @State private var applied = CorrelationQuery()
    @State private var message = ""
    @State private var working = true
    @State private var writing = false

    // Refresh live on the recording clock instead of reindexing at display rate.
    private struct Revision: Equatable {
        let tick: Double?
        let voiceCount: Int
        let motionCount: Int
        let lines: Int
        let goals: Int
        let search: String
        let settings: [Double]
        let direction: CorrelationQuery.Direction
        let selection: Set<String>?
    }

    private var revision: Revision {
        Revision(tick: live ? floor(time / 2) : nil, voiceCount: live ? 0 : voice.count,
                 motionCount: live ? 0 : events.count, lines: live ? 0 : lines.count,
                 goals: live ? 0 : milestones.count, search: search,
                 settings: [window, pitch, level, pause], direction: direction, selection: selection)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("Sequences", systemImage: "waveform.path.ecg")
                    .font(.system(size: 18, weight: .semibold)).foregroundStyle(HUDStyle.aqua)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(HUDStyle.secondary)
                    TextField("Try “budget” + face, or pause > 2s then higher pitch", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help("Clear query")
                    }
                }.padding(9).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 7))
                Menu("Export") {
                    Button("JSON report") { export(json: true) }
                    Button("CSV measurements") { export(json: false) }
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
                Divider()
                Text("Search examples").font(.headline)
                ForEach(["goal + pitch", "pause > 2s + posture + pitch", "blink then higher pitch", "“budget” + face"], id: \.self) { example in
                    Button(example) { search = example }
                        .buttonStyle(.plain).foregroundStyle(HUDStyle.aqua)
                }
                Divider()
                Group {
                    Text("Query terms override controls. Use “then” to require an order. Put spoken words in quotes.")
                    Text("Pitch and level compare 300 ms of mixed audio with up to six earlier seconds.")
                    Text("Pause means a measured quiet mix at or below −46 dBFS. A gap is missing caption coverage.")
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
                        }.buttonStyle(.plain).disabled(live)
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
        guard !live else { return }
        onSeek(max(0, when - 1))
        dismiss()
    }

    @MainActor private func update() async {
        working = true
        try? await Task.sleep(for: .milliseconds(140))
        guard !Task.isCancelled else { return }
        let revision = revision, lines = lines, events = events, voice = voice, marks = milestones
        let time = time, live = live
        let task = Task.detached(priority: .userInitiated) {
            let options = revision.settings
            let query = CorrelationQuery(revision.search, seconds: options[0], pitch: options[1],
                                         level: options[2], quiet: options[3], direction: revision.direction)
            let index = CorrelationEngine(lines: lines, events: events, voice: voice, milestones: marks,
                                          through: live ? time : .infinity, live: live)
            var rows = index.search(query)
            var totals: [Set<String>: Int] = [:]
            for row in rows { totals[row.signature, default: 0] += 1 }
            if let signature = revision.selection { rows.removeAll { $0.signature != signature } }
            return (query, rows, totals)
        }
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        guard !Task.isCancelled else { return }
        applied = result.0
        rows = result.1
        totals = result.2
        working = false
    }

    @MainActor private func export(json: Bool) {
        let panel = NSSavePanel()
        let ext = json ? "json" : "csv"
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = "LieToMe-Sequences." + ext
        panel.message = "Save matching measurements, goal labels, track numbers and times in plain text. No media, transcript text or speaker names are included."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let report = CorrelationReport(rows, query: applied)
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
