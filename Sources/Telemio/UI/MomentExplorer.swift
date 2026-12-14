import SwiftUI

struct MomentMark: Identifiable, Equatable, Codable, Sendable {
    var id = UUID()
    var time: Double
    var label: String
}

/// A caption is evidence of text occupying an interval. Neither overlaps nor
/// gaps in captions establish that anyone interrupted or fell silent.
struct MomentIndex: Sendable {
    enum Scope: String, CaseIterable, Sendable {
        case all = "All", captions = "Words", timing = "Timing", motion = "Motion", marks = "Bookmarks"

        var icon: String {
            switch self {
            case .all: "list.bullet"
            case .captions: "text.quote"
            case .timing: "waveform"
            case .motion: "viewfinder"
            case .marks: "bookmark.fill"
            }
        }

        var tint: Color {
            switch self {
            case .captions, .all: HUDStyle.aqua
            case .timing: HUDStyle.mint
            case .motion: HUDStyle.gold
            case .marks: Color(red: 0.77, green: 0.69, blue: 1)
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let id: String
        let time: Double
        let kind: Scope
        let name: String
        let detail: String
        var markID: UUID?
        var acoustics: String?
        var leadIn: Double { max(0, time - 1) }
    }

    struct Coverage: Sendable, Equatable {
        let speaker: String
        let seconds: Double
    }

    private(set) var rows: [Row] = []
    private(set) var coverage: [Coverage] = []

    init(lines: [TranscriptLine], events: [MotionEvent], marks: [MomentMark], duration: Double, live: Bool, audio: VoiceTrace = VoiceTrace()) {
        guard duration.isFinite, duration >= 0 else { return }
        let cues = lines.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.start < duration
                && $0.end > $0.start && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted { $0.start < $1.start }

        var edges: [(time: Double, change: Int)] = []
        var through: Double?
        var lastEnd: [String: Double] = [:]
        var totals: [String: Double] = [:]
        for (i, cue) in cues.enumerated() {
            if Task.isCancelled { return }
            let speaker = cue.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            rows.append(Row(id: "c\(i)", time: cue.start, kind: .captions,
                            name: speaker.isEmpty ? "Unlabelled" : speaker, detail: cue.text,
                            acoustics: live ? nil : audio.summary(from: cue.start, to: min(duration, cue.end))))
            // Live quotes are timestamped annotations, never speech intervals.
            if live { continue }
            let end = min(duration, cue.end)
            if let previous = through, cue.start - previous >= 0.5 {
                rows.append(Row(id: "g\(i)", time: previous, kind: .timing, name: "Caption gap",
                                detail: Self.interval(cue.start - previous) + " without captions"))
            }
            through = max(through ?? 0, end)
            if speaker.isEmpty { continue }

            // Only add new coverage. Nested cues from one speaker must never
            // inflate their duration or count as two simultaneous voices.
            let start = max(cue.start, lastEnd[speaker] ?? 0)
            if start < end {
                totals[speaker, default: 0] += end - start
                lastEnd[speaker] = end
                edges.append((start, 1))
                edges.append((end, -1))
            }
        }
        coverage = totals.map { Coverage(speaker: $0.key, seconds: $0.value) }.sorted {
            $0.seconds == $1.seconds ? $0.speaker < $1.speaker : $0.seconds > $1.seconds
        }

        // Sweep half-open intervals. Coalescing ties prevents phantom overlaps
        // when one speaker finishes precisely as the next one starts.
        edges.sort { $0.time < $1.time }
        var count = 0, i = 0
        var overlapStart: Double?
        while i < edges.count {
            let time = edges[i].time
            repeat {
                count += edges[i].change
                i += 1
            } while i < edges.count && edges[i].time == time
            if count >= 2 && overlapStart == nil { overlapStart = time }
            if count < 2, let start = overlapStart {
                rows.append(Row(id: "o\(i)", time: start, kind: .timing, name: "Caption overlap",
                                detail: Self.interval(time - start) + " with multiple speaker labels"))
                overlapStart = nil
            }
        }

        for (i, event) in events.enumerated() where event.isConfirmed(through: duration) && event.end <= duration {
            rows.append(Row(id: "m\(i)", time: event.start, kind: .motion, name: "Track \(event.track)",
                            detail: event.label + "  " + HUDMetric.percent(event.change)))
        }
        for mark in marks where mark.time.isFinite && mark.time >= 0 && mark.time <= duration {
            rows.append(Row(id: mark.id.uuidString, time: mark.time, kind: .marks, name: "Bookmark",
                            detail: mark.label, markID: mark.id))
        }
        rows.sort { $0.time < $1.time }
    }

    static func interval(_ seconds: Double) -> String {
        if seconds < 0.01 { return "<0.01 s" }
        return String(format: seconds < 1 ? "%.2f s" : "%.1f s", seconds)
    }

    func matches(_ scope: Scope, query: String, includeFollowing: Bool = false) -> [Row] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped: (Row) -> Bool = { scope == .all || $0.kind == scope }
        if search.isEmpty { return scope == .all ? rows : rows.filter(scoped) }
        let searchClock = search.contains(":")
        func hit(_ row: Row) -> Bool {
            guard !Task.isCancelled else { return false }
            return row.name.localizedStandardContains(search)
                || row.detail.localizedStandardContains(search)
                || (searchClock && HUDTime.clock(row.time).contains(search))
        }
        guard includeFollowing else { return rows.filter { scoped($0) && hit($0) } }
        // Find matches across every lane before filtering. A search for the word
        // "budget" in the Motion lane can then find nearby movement without
        // treating the moving face as the person who spoke.
        let times = rows.compactMap { hit($0) ? $0.time : nil }
        var next = 0
        return rows.filter { row in
            while next < times.count && times[next] < row.time - 5 { next += 1 }
            return scoped(row) && next < times.count && times[next] <= row.time
        }
    }
}

struct MomentExplorer: View {
    let lines: [TranscriptLine]
    let events: [MotionEvent]
    @Binding var marks: [MomentMark]
    let time: Double
    let duration: Double
    let live: Bool
    let onSeek: (Double) -> Void
    var audio = VoiceTrace()
    var audioTrack = 1

    @Environment(\.dismiss) private var dismiss
    @State private var scope: MomentIndex.Scope = .all
    @State private var query = ""
    @State private var following = false
    @State private var editing: MomentMark?
    @State private var pendingDelete: UUID?
    @State private var index = MomentIndex(lines: [], events: [], marks: [], duration: 0, live: false)
    @State private var matches: [MomentIndex.Row] = []
    @State private var filtering: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    @FocusState private var labelFocused: Bool

    // The playhead moves on every tick. Only refresh the index on appended
    // data, capped live buffer rotation, or edits within this sheet.
    private struct Revision: Equatable {
        let lines: [TranscriptLine]
        let count: Int
        let last: Double?
        let duration: Double?
        let marks: [MomentMark]
        let live: Bool
        let pointCount: Int
    }

    private var revision: Revision {
        Revision(lines: lines, count: events.count, last: events.last?.end,
                 duration: live ? nil : duration, marks: marks, live: live, pointCount: live ? 0 : audio.points.count)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text("Moments").font(.title2.weight(.semibold))
                Text(HUDTime.clock(time)).font(.body.monospacedDigit()).foregroundStyle(HUDStyle.aqua)
                Spacer()
                HStack {
                    Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.plain).keyboardShortcut("f").help("Find a moment (⌘F)")
                    TextField("Search words, speaker or time", text: $query)
                        .textFieldStyle(.plain).focused($searchFocused).accessibilityIdentifier("search.query")
                        .onSubmit { if !live, let first = matches.first { jump(first) } }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help("Clear search")
                    }
                }
                .padding(.horizontal, 10).frame(width: 290, height: 30)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(20)
            Divider()
            HStack(spacing: 0) {
                results
                Divider()
                sidebar.frame(width: 245)
            }
        }
        .frame(width: 820, height: 610)
        .background(HUDStyle.panel).tint(HUDStyle.aqua).preferredColorScheme(.dark)
        .task(id: revision) {
            let lines = lines, events = events, marks = marks, duration = duration, live = live, audio = audio
            let task = Task.detached(priority: .userInitiated) {
                MomentIndex(lines: lines, events: events, marks: marks, duration: duration, live: live, audio: audio)
            }
            let updated = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            index = updated
            refresh()
        }
        .onDisappear { filtering?.cancel() }
        .onChange(of: query) {
            if query.isEmpty { following = false }
            refresh()
        }
        .onChange(of: following) { refresh() }
        .onChange(of: scope) { refresh() }
        .confirmationDialog("Remove this bookmark?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("Remove bookmark", role: .destructive) {
                if let id = pendingDelete {
                    marks.removeAll { $0.id == id }
                    if editing?.id == id { editing = nil }
                }
            }
        }
    }

    private func refresh() {
        filtering?.cancel()
        let index = index, scope = scope, query = query, following = following
        matches = []
        filtering = Task {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(75)) }
            guard !Task.isCancelled else { return }
            let task = Task.detached(priority: .userInitiated) {
                index.matches(scope, query: query, includeFollowing: following)
            }
            let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            matches = result
        }
    }

    private func jump(_ row: MomentIndex.Row) {
        guard !live, let target = HUDTime.replayTarget(row.time, duration: duration) else { return }
        onSeek(target)
        dismiss()
    }

    private var results: some View {
        VStack(spacing: 0) {
            Picker("Filter", selection: $scope) {
                ForEach(MomentIndex.Scope.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
            }.pickerStyle(.segmented).labelsHidden().padding(16)
            HStack {
                Text("\(matches.count) " + (matches.count == 1 ? "moment" : "moments"))
                Spacer()
                if !query.isEmpty {
                    Toggle("Include next 5 s", isOn: $following)
                        .help("Show results up to five seconds after a match in any category.")
                    Spacer()
                }
                Text(live ? "Live review only" : "Select a moment for a 1 s lead-in")
            }
            .font(.caption).foregroundStyle(HUDStyle.secondary).padding(.horizontal, 19).padding(.bottom, 12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches) { row in
                            resultRow(row).id(row.id)
                            Divider().padding(.leading, 18)
                        }
                    }
                }
                .onChange(of: matches.first?.id) { previous, _ in
                    if previous == nil, query.isEmpty, scope == .all,
                       let current = matches.last(where: { $0.time <= time }) {
                        proxy.scrollTo(current.id, anchor: .center)
                    } else if let first = matches.first {
                        proxy.scrollTo(first.id, anchor: .top)
                    }
                }
                .overlay {
                    if matches.isEmpty {
                        VStack(spacing: 9) {
                            Image(systemName: scope.icon).font(.title2).foregroundStyle(scope.tint)
                            Text(emptyMessage).font(.callout).multilineTextAlignment(.center)
                                .foregroundStyle(HUDStyle.secondary).frame(maxWidth: 320)
                        }
                    }
                }
            }
        }.background(.black.opacity(0.16))
    }

    private var emptyMessage: String {
        if !query.isEmpty { return "No matches. Try a different word or filter." }
        switch scope {
        case .marks: return "Use ⌘B to mark a moment at the playhead."
        case .timing: return live ? "Logged quotes have no speech timing." : "No caption gaps of 0.5 s or longer or overlapping speaker labels."
        case .captions: return "No transcript in this session."
        case .motion: return "No movement markers in this session."
        case .all: return "Captions, movement and your bookmarks appear here."
        }
    }

    private func resultRow(_ row: MomentIndex.Row) -> some View {
        HStack(spacing: 12) {
            Button { jump(row) } label: {
                HStack(alignment: .top, spacing: 10) {
                    Text(HUDTime.clock(row.time)).font(.callout.monospacedDigit()).frame(width: 70, alignment: .leading)
                    Image(systemName: row.kind.icon).frame(width: 18)
                    Text(row.name).font(.callout.weight(.semibold)).lineLimit(1)
                        .frame(width: 110, alignment: .leading).help(row.name)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.detail).multilineTextAlignment(.leading).foregroundStyle(.white.opacity(0.91))
                        if let detail = row.acoustics {
                            Text(detail).font(.caption.monospacedDigit()).foregroundStyle(HUDStyle.secondary)
                                .help("All sounds on track \(audioTrack) in this caption interval. Pitch is the median of periodic windows. Level is the highest 100 ms RMS.")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.foregroundStyle(row.kind.tint).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(live).accessibilityIdentifier("search.hit.\(row.id)")
            if let id = row.markID {
                Button { edit(marks.first { $0.id == id }) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.plain).help("Rename bookmark")
                Button { pendingDelete = id } label: { Image(systemName: "trash") }
                    .buttonStyle(.plain).help("Remove bookmark")
            } else if !live {
                Button { edit(MomentMark(time: row.time, label: "")) } label: { Image(systemName: "bookmark") }
                    .buttonStyle(.plain).help("Bookmark this moment")
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(abs(row.time - time) < 0.5 ? row.kind.tint.opacity(0.09) : Color.clear)
    }

    private func edit(_ mark: MomentMark?) {
        editing = mark
        labelFocused = true
    }

    private func save() {
        guard var mark = editing else { return }
        mark.label = mark.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mark.label.isEmpty else { return }
        if let i = marks.firstIndex(where: { $0.id == mark.id }) {
            marks[i] = mark
        } else {
            marks.append(mark)
        }
        editing = nil
        query = ""
        scope = .marks
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let draft = editing {
                Label("Bookmark at " + HUDTime.clock(draft.time), systemImage: "bookmark.fill").font(.headline)
                TextField("Short label", text: Binding(
                    get: { editing?.label ?? "" }, set: { editing?.label = String($0.prefix(180)) }
                )).focused($labelFocused).onSubmit { save() }
                HStack {
                    Button("Cancel") { editing = nil }
                    Spacer()
                    Button("Save", action: save).buttonStyle(.borderedProminent)
                        .disabled(draft.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Button {
                    edit(MomentMark(time: time, label: ""))
                } label: {
                    Label("Add bookmark", systemImage: "bookmark").frame(maxWidth: .infinity)
                }
                .keyboardShortcut("b").controlSize(.large)
                .disabled(!time.isFinite || time < 0 || time > duration)
            }
            Divider()
            Text("Caption coverage").font(.headline)
            if live || index.coverage.isEmpty {
                Text(live ? "Logged quotes have no measured duration." : "Add speaker-labelled captions to compare durations.")
                    .font(.callout).foregroundStyle(HUDStyle.secondary)
                Spacer()
            } else {
                Text("Estimated speaking time by label").font(.caption).foregroundStyle(HUDStyle.secondary)
                ScrollView {
                    LazyVStack(spacing: 16) {
                        ForEach(index.coverage, id: \.speaker) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(item.speaker).lineLimit(1).help(item.speaker)
                                    Spacer()
                                    Text(MomentIndex.interval(item.seconds)).monospacedDigit()
                                        .foregroundStyle(HUDStyle.mint)
                                }
                                ProgressView(value: min(1, item.seconds / max(duration, 0.001)))
                                    .progressViewStyle(.linear).tint(HUDStyle.mint)
                            }
                        }
                    }
                }
            }
            Divider()
            Text(live
                ? "Face tracks are independent of speakers. Live media cannot be replayed."
                : "Bars show each label’s share of the recording. Caption gaps and overlaps may reflect subtitle timing. Face tracks are independent of speakers.")
                .font(.caption).foregroundStyle(HUDStyle.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(18)
    }
}
