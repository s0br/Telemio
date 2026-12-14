import SwiftUI

/// Jev is a fixed-choice review, never a fallback for a free-form question.
struct JevPanel: View {
    @Environment(\.dismiss) private var dismiss
    let lines: [TranscriptLine]
    let source: UUID
    let canSeek: Bool
    let onSeek: (Double) -> Void
    let back: () -> Void
    @State private var index: Int
    @State private var context = false
    @State private var reaction = false
    @State private var settings = false
    @State private var usage: JevUsage?
    @State private var preview: JevReview?
    @State private var consent = false
    @State private var receipt: JevClient.Receipt?
    @State private var message = ""
    @State private var task: Task<Void, Never>?

    init(lines: [TranscriptLine], through time: Double, focus: Double, source: UUID,
         live: Bool, canSeek: Bool, onSeek: @escaping (Double) -> Void, back: @escaping () -> Void) {
        let rows = JevReview.eligible(lines, through: time, live: live)
        self.lines = rows
        self.source = source
        self.canSeek = canSeek
        self.onSeek = onSeek
        self.back = back
        _index = State(initialValue: JevReview.focus(rows, at: focus))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 14) {
                if preview == nil {
                    Button("Ask AI", systemImage: "chevron.left", action: back)
                    Text("Jev sales review").font(.title2.bold())
                    Spacer()
                    Button(settings ? "Back to review" : "Jev settings", systemImage: "gearshape") {
                        settings.toggle()
                        message = ""
                        if !settings { Task { await refresh() } }
                    }
                } else {
                    Text("Review TypeSafe request").font(.title2.bold())
                    Spacer()
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if settings {
                ScrollView { JevSettings().padding(6) }
            } else if let preview, let usage {
                confirmation(preview, usage)
            } else if lines.isEmpty {
                ContentUnavailableView("Select a captioned meeting", systemImage: "captions.bubble",
                    description: Text("Import or transcribe a recording, or wait for a completed live caption. No request was made."))
            } else {
                HStack(alignment: .top, spacing: 16) {
                    captions.frame(width: 350)
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                if let receipt { result(receipt) }
                                else {
                                    Text("What did this speaker ask for?").font(.headline)
                                    Text("Distinguish a pricing question from a budget objection, check for a proposed next step, and get a follow-up to try.").foregroundStyle(.secondary)
                                    Text("Selected words").font(.caption.bold()).foregroundStyle(HUDStyle.aqua)
                                    Text(verbatim: lines[index].text).textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let usage {
                            JevMeter(usage: usage)
                            if receipt == nil {
                                HStack {
                                    Button(usage.enabled ? "Review request…" : "Preview prompt") { prepare() }
                                        .buttonStyle(.borderedProminent).foregroundStyle(.black)
                                        .accessibilityIdentifier("jev.preview")
                                    if !usage.enabled {
                                        Button("Set up Jev") { settings = true }
                                            .accessibilityIdentifier("jev.setup")
                                    }
                                }
                            }
                        }
                    }
                }
                Text("Only the caption text you approve goes to TypeSafe. Check for names and sensitive details in the words.").font(.callout).foregroundStyle(.secondary)
            }
            if !message.isEmpty {
                Text(message).foregroundStyle(HUDStyle.gold).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .task { await refresh() }
            .onDisappear { task?.cancel() }
    }

    private var captions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose one turn").font(.headline)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(lines.indices, id: \.self) { i in
                            let line = lines[i]
                            let isNeighbor = context && abs(i - index) == 1
                            Button {
                                index = i
                                reset()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(HUDTime.precise(line.start)).monospacedDigit()
                                        Text(verbatim: line.speaker).lineLimit(1)
                                        Spacer()
                                        if index == i { Text("Selected") }
                                        else if isNeighbor { Text("Context") }
                                    }.font(.caption).foregroundStyle(index == i || isNeighbor ? HUDStyle.aqua : HUDStyle.secondary)
                                    Text(verbatim: line.text).lineLimit(3).multilineTextAlignment(.leading)
                                }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(HUDStyle.aqua.opacity(index == i ? 0.13 : isNeighbor ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(i)
                        }
                    }
                }.onAppear { reader.scrollTo(index, anchor: .center) }
            }
            Toggle("Include one turn before and after", isOn: $context)
                .disabled(lines.count < 2).onChange(of: context) { _, _ in reset() }
            Toggle("Check for a stated reaction", isOn: $reaction)
                .onChange(of: reaction) { _, _ in reset() }
            if canSeek {
                Button("Go to \(HUDTime.precise(lines[index].start))", systemImage: "play.rectangle") {
                    let time = lines[index].start
                    dismiss()
                    onSeek(time)
                }
            }
        }.toggleStyle(.checkbox)
    }

    @ViewBuilder private func result(_ receipt: JevClient.Receipt) -> some View {
        let answer = receipt.result
        Text("Jev suggestion").font(.caption.bold()).foregroundStyle(HUDStyle.aqua)
        Text(answer.move.title).font(.title2.weight(.semibold))
        if let topic = answer.topic { Text(topic).foregroundStyle(.secondary) }
        Text(verbatim: "“\(lines[index].text)”").textSelection(.enabled)
        if let label = answer.reaction {
            Text("Possible stated reaction · " + label.title).foregroundStyle(HUDStyle.aqua)
        } else if reaction {
            Text("No clear self-description confirmed.").foregroundStyle(.secondary)
        }
        Text("Follow-up to try").font(.headline)
        Text(answer.move.followUp).textSelection(.enabled)
        Text("Check the original turn. This suggestion does not change goals, participant labels or saved reviews.").foregroundStyle(.secondary)
        Text(receipt.cached ? "Reused on this Mac · no new call" :
             "\(answer.tokens) input tokens · est. \(JevReview.cost(answer.tokens))")
            .font(.caption).monospacedDigit()
    }

    @ViewBuilder private func confirmation(_ request: JevReview, _ usage: JevUsage) -> some View {
        Text("POST " + JevReview.endpoint.absoluteString + "  ·  " + JevReview.model).font(.callout.monospaced())
        Text("If sent · 1 call · \(request.questions.count) questions · reserve \(request.reserve) tokens (est. \(JevReview.cost(request.reserve)))")
            .foregroundStyle(HUDStyle.aqua)
        Text("Exact JSON body. Your key is added separately. A failed or interrupted call keeps its reservation.").font(.callout)
        ScrollView {
            Text(verbatim: request.preview).font(.system(.caption, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        JevMeter(usage: usage)
        if usage.enabled && usage.attempts < usage.daily && usage.total + request.reserve <= usage.monthly {
            Toggle("I have permission to share this text with TypeSafe.", isOn: $consent)
                .toggleStyle(.checkbox).disabled(task != nil).accessibilityIdentifier("jev.consent")
        } else {
            Text(usage.enabled ? JevError.budget.rawValue : "Preview only. Enable Jev in Settings to send.")
                .foregroundStyle(HUDStyle.gold)
        }
        HStack {
            if task == nil {
                Button("Back") { preview = nil; consent = false }
                Spacer()
                if usage.enabled {
                    Button("Send once to Jev") { submit(request, usage: usage) }
                        .disabled(!consent).buttonStyle(.borderedProminent).foregroundStyle(.black)
                        .accessibilityIdentifier("jev.send")
                } else {
                    Button("Set up Jev") { preview = nil; settings = true }
                }
            } else {
                ProgressView().controlSize(.small)
                Text("Waiting for Jev…")
                Spacer()
                Button("Cancel") { task?.cancel() }
            }
        }
    }

    private func reset() {
        message = ""
        preview = nil
        consent = false
        receipt = nil
    }

    private func refresh() async {
        do { usage = try await JevClient.shared.usage() }
        catch { usage = nil; message = (error as? JevError ?? .storage).rawValue }
    }

    private func prepare() {
        reset()
        do {
            let request = try JevReview(lines: lines, index: index, context: context, reaction: reaction)
            let target = index, adjacent = context
            Task {
                await refresh()
                guard let usage else { return }
                let hit = await JevClient.shared.cached(request, revision: usage.revision, source: source)
                guard index == target, context == adjacent,
                      reaction == (request.questions["reaction"] != nil), !settings, preview == nil else { return }
                if let hit { receipt = hit }
                else { preview = request }
            }
        } catch { message = JevError.size.rawValue }
    }

    private func submit(_ request: JevReview, usage: JevUsage) {
        guard task == nil, consent, preview?.body == request.body else { return }
        let approved = consent
        task = Task {
            defer { task = nil }
            do {
                let value = try await JevClient.shared.classify(request, revision: usage.revision,
                                                                source: source, consent: approved)
                try Task.checkCancellation()
                receipt = value
            } catch {
                message = Task.isCancelled ? "Cancelled. Check usage before sending again." :
                    (error as? JevError ?? .failed).rawValue
            }
            preview = nil
            consent = false
            await refresh()
        }
    }
}
